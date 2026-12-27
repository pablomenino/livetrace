#!/usr/bin/env zsh
# =============================================================================
# Live Trace (livetrace.sh)
# =============================================================================
# Author: Pablo Meniño
# Source: https://github.com/pablomenino/livetrace
# License: GPLv3 (see the LICENSE file)
# SPDX-License-Identifier: GPL-3.0-only
# Description: Continuous traceroute monitor with a live panel: every hop to
#              the target with its packet loss, RTT and recent history. Shows
#              where a problem starts, detects route changes, logs to plain
#              text and CSV, and sends desktop notifications and audio alerts.
#
# Usage:
#   livetrace.sh                       # Use the values in livetrace.cfg.
#   livetrace.sh [target]              # Custom target.
#   livetrace.sh [target] [interval]   # Custom target and interval (seconds).
#   livetrace.sh -c FILE [...]         # Use another configuration file.
#   livetrace.sh -h                    # Show help.
#   livetrace.sh -v                    # Show version.
#
# Default values are in livetrace.cfg, next to this script.
# This is a Zsh script: run it directly or with "zsh", not with "sh" or "bash".
# =============================================================================

if [ -z "$ZSH_VERSION" ]; then
  echo "Error: Live Trace needs zsh. Run it directly: ./livetrace.sh" >&2
  exit 1
fi

emulate zsh
zmodload zsh/datetime || exit 1   # EPOCHSECONDS, EPOCHREALTIME and strftime.
zmodload zsh/system || exit 1     # sysread and syswrite.

APP_NAME="Live Trace"
APP_VERSION="1.0.0"
APP_AUTHOR="Pablo Meniño"
APP_URL="https://github.com/pablomenino/livetrace"

SCRIPT_NAME="${0:t}"
SCRIPT_DIR="${0:A:h}"             # Real directory, also if run from a symlink.

# =============================================================================
# Configuration
# =============================================================================

# Values used if they are not set in the configuration file.
TARGET="8.8.8.8"
INTERVAL=2
TIMEOUT_MS=1000
MAX_HOPS=30
PROBE=icmp
TRACEROUTE_OPTIONS=""
SHOW_PANEL=yes
RECENT_CHECKS=20
LOSS_WARNING=5
DOWN_AFTER=3
LOSS_ALERT=20
ROUTE_CONFIRM=3
LOG_ENABLED=yes
LOG_CSV=yes
LOG_DIR="$HOME/Syslog/livetrace"
NOTIFICATIONS=yes
SOUND=yes
SOUND_FILE="/System/Library/Sounds/Glass.aiff"

die() {
  echo "Error: $1" >&2
  exit 1
}

usage() {
  cat <<HELP
$APP_NAME v$APP_VERSION - Traceroute monitor with a live panel.

Usage: $SCRIPT_NAME [-c FILE] [target] [interval]

  target     Host to monitor (default: $TARGET)
  interval   Time between rounds in seconds (default: $INTERVAL)
  -c FILE    Configuration file (default: livetrace.cfg next to the script)
  -h         Show this help
  -v         Show version

© $APP_AUTHOR - $APP_URL
HELP
}

# ---- Command line options --------------------------------------------------
config_file=""
show_help=0
while getopts ":c:hv" option; do
  case "$option" in
    c) config_file="$OPTARG" ;;
    h) show_help=1 ;;
    v) echo "$APP_NAME v$APP_VERSION"; exit 0 ;;
    :) die "option -$OPTARG needs a value." ;;
    *) die "unknown option -$OPTARG. Use -h for help." ;;
  esac
done
shift $(( OPTIND - 1 ))

# ---- Load the configuration file -------------------------------------------
if [[ -n "$config_file" ]]; then
  [[ -r "$config_file" ]] || die "cannot read configuration file: $config_file"
else
  config_file="$SCRIPT_DIR/livetrace.cfg"
fi
if [[ -r "$config_file" ]]; then
  source "${config_file:A}" || die "invalid configuration file: $config_file"
fi

if (( show_help )); then
  usage
  exit 0
fi

(( $# <= 2 )) || die "too many arguments. Use -h for help."
target="${1:-$TARGET}"
interval="${2:-$INTERVAL}"

# From here, use "." as decimal separator (needed to read and print the RTT).
export LC_NUMERIC=C

# ---- Validate values -------------------------------------------------------
is_number() { [[ "$1" == (<->(|.<->)|.<->) ]] }

[[ "$target" != *:* ]] || die "only IPv4 is supported: $target"
[[ "$target" == [[:alnum:]]* && "$target" != *[^[:alnum:]._-]* ]] || die "invalid target: $target"
is_number "$interval" && (( interval > 0 )) || die "invalid interval: $interval"
for name in TIMEOUT_MS RECENT_CHECKS DOWN_AFTER ROUTE_CONFIRM; do
  [[ "${(P)name}" == <1-> ]] || die "invalid $name: ${(P)name}"
done
[[ "$MAX_HOPS" == <1-64> ]] || die "MAX_HOPS must be between 1 and 64."
[[ "$PROBE" == (icmp|udp) ]] || die "PROBE must be icmp or udp."
for name in LOSS_WARNING LOSS_ALERT; do
  is_number "${(P)name}" && (( ${(P)name} > 0 )) || die "invalid $name: ${(P)name}"
done
for name in SHOW_PANEL LOG_ENABLED LOG_CSV NOTIFICATIONS SOUND; do
  [[ "${(P)name}" == (yes|no) ]] || die "$name must be yes or no."
done

# ---- Traceroute command ----------------------------------------------------
[[ -x /usr/sbin/traceroute ]] && path+=(/usr/sbin)
command -v traceroute >/dev/null || die "traceroute not found in PATH."

# One probe, numeric output. macOS needs a wait of 2 seconds or more, so the
# shorter TIMEOUT_MS is applied by this script when it reads the results.
typeset -i probe_wait=$(( (TIMEOUT_MS + 999) / 1000 ))
(( probe_wait < 2 )) && probe_wait=2
trace_command=(traceroute -n -q 1 -w $probe_wait)
[[ "$PROBE" == icmp ]] && trace_command+=(-I)
[[ "$OSTYPE" == linux* ]] && trace_command+=(-4)
trace_command+=(${(z)TRACEROUTE_OPTIONS})

# Resolve the target once, so every probe goes to the same address. The address
# is in the first line: "traceroute to name (address), 1 hops max, ...".
trace_output=$("${trace_command[@]}" -f 1 -m 1 "$target" 2>&1)
if [[ "$trace_output" == *"traceroute to "*\(<0-255>.<0-255>.<0-255>.<0-255>\)* ]]; then
  target_ip="${${trace_output#*traceroute to *\(}%%\)*}"
else
  die "cannot trace $target: ${${trace_output%%$'\n'*}:-no output from traceroute}"
fi

# ---- Alerts: only if the macOS tools are available -------------------------
command -v osascript >/dev/null || NOTIFICATIONS=no
command -v afplay >/dev/null && [[ -r "$SOUND_FILE" ]] || SOUND=no

# =============================================================================
# State
# =============================================================================

# Statistics of each hop, by TTL. The target has its own entry after the last
# possible hop, because its distance can change.
typeset -i DEST=$(( MAX_HOPS + 1 ))
typeset -a hop_ip hop_sent hop_recv hop_last hop_min hop_max hop_sum hop_jitter
typeset -a hop_history               # One character per check: 1-8 = RTT, x = lost.
typeset -a hop_new_ip hop_new_count  # New address seen, not confirmed yet.
typeset -a hop_away                  # Replies since the known address was seen.
typeset -a hop_limited               # Rounds dropping probes with the target fine.
typeset -a hop_learn_until           # Until this round, new addresses are learned.
typeset -a hop_previous_ip           # Address before the last route change.
typeset -a hop_other_ips             # Addresses that alternate (load balancing).

# Results of the current round, by TTL.
typeset -a result_ip result_rtt result_blocked

typeset -i route_length=0            # Hops to the target. 0 = not reached yet.
typeset -i last_hop=0                # Last hop that replied (target not reached).
typeset -i settle_round=0              # Until this round, the first route can change.
typeset -i shorter_count=0 shorter_seen=0
typeset -i rounds=0 lost_in_a_row=0 outages=0 route_changes=0
typeset -i last_change_round=-1000 loss_check_from=0 high_loss=0 ever_up=0
typeset -i start_time=$EPOCHSECONDS down_since=0
typeset -i panel_lines=0             # Panel lines currently on screen.
typeset -i panel_enabled=0 term_columns=80 term_rows=24
typeset -a events=() route_events=()
typeset -A hop_note=()               # Note of each hop: start, last or limit.
state="WAIT"                         # WAIT, UP or DOWN.
diagnosis="" diagnosis_level=0       # Level: 0 = good, 1 = warning, 2 = bad.

typeset -i tty_fd=-1                 # Copy of the terminal, to read its size.
if [[ "$SHOW_PANEL" == yes && -t 1 ]]; then
  panel_enabled=1
  exec {tty_fd}>&1
fi

# ---- Text styles -----------------------------------------------------------
reset=$'\e[0m' bold=$'\e[1m' dim=$'\e[2m' eol=$'\e[K'
red=$'\e[31m' green=$'\e[32m' yellow=$'\e[33m' gray=$'\e[38;5;240m'

# ---- Logo ------------------------------------------------------------------
logo=(
  "───── L I V E ─────"
  "▀█▀ █▀█ █▀█ █▀▀ █▀▀"
  " █  █▀▄ █▀█ █   █▀▀"
  " █  █ █ █ █ █▄▄ █▄▄"
)
# Colors of each logo line: blue gradient, red while DOWN.
logo_up=("$bold" $'\e[38;5;45m' $'\e[38;5;39m' $'\e[38;5;33m')
logo_down=("$bold" "$red" "$red" "$red")

# The full panel needs UTF-8: without it, "─" counts as more than one character.
probe_char="─"
typeset -i utf8=$(( $#probe_char == 1 ))
bars=(▁ ▂ ▃ ▄ ▅ ▆ ▇ █)

# =============================================================================
# Functions
# =============================================================================

# ---- Logs ------------------------------------------------------------------
if [[ "$LOG_ENABLED" == yes ]]; then
  mkdir -p "$LOG_DIR" || die "cannot create log directory: $LOG_DIR"
  log_file="$LOG_DIR/$(strftime '%Y%m%d_%H%M%S' $start_time)_livetrace_${target}.log"
  : >> "$log_file" || die "cannot write to $LOG_DIR"
  if [[ "$LOG_CSV" == yes ]]; then
    log_file_csv="${log_file:r}.csv"
    echo "date,time,round,hop,host,status,rtt" >> "$log_file_csv" || die "cannot write to $LOG_DIR"
  fi
fi

# Write one line to the plain text log.
log_event() {
  [[ "$LOG_ENABLED" == yes ]] || return 0
  echo "$(strftime '%Y/%m/%d %H:%M:%S' $EPOCHSECONDS) - $1" >> "$log_file"
}

# Write the results of this round to the CSV log, in a single write.
typeset -a csv_rows=()
log_round() {
  [[ "$LOG_ENABLED" == yes && "$LOG_CSV" == yes ]] || return 0
  print -rl -- "${(@)csv_rows/#/$(strftime '%Y/%m/%d,%H:%M:%S' $EPOCHSECONDS),$rounds,}" >> "$log_file_csv"
}

# ---- Alerts ----------------------------------------------------------------
# Usage: send_alert <message> <subtitle>
send_alert() {
  if [[ "$NOTIFICATIONS" == yes ]]; then
    osascript -e "display notification \"$1\" with title \"$APP_NAME\" subtitle \"$2\"" &>/dev/null &!
  fi
  if [[ "$SOUND" == yes ]]; then
    afplay "$SOUND_FILE" &>/dev/null &!
  fi
}

# Add an event: shown above the panel and saved to the log.
# Usage: add_event <message> [alert subtitle]
add_event() {
  events+=("$(strftime '%Y/%m/%d %H:%M:%S' $EPOCHSECONDS) | $1")
  log_event "$1"
  [[ -n "$2" ]] && send_alert "$1" "$2"
  return 0
}

# ---- Statistics ------------------------------------------------------------
# Usage: reset_stats <hop>
reset_stats() {
  hop_sent[$1]=0 hop_recv[$1]=0 hop_last[$1]="" hop_min[$1]=0 hop_max[$1]=0
  hop_sum[$1]=0 hop_jitter[$1]=0
}

# Forget everything about a hop.
clear_hop() {
  reset_stats $1
  hop_ip[$1]="" hop_previous_ip[$1]="" hop_history[$1]="" hop_new_ip[$1]="" hop_new_count[$1]=0 hop_away[$1]=0 hop_other_ips[$1]=""
  hop_limited[$1]=0 hop_learn_until[$1]=$(( rounds + 10 ))
}

for (( i = 1; i <= DEST; i++ )); do clear_hop $i; done
hop_ip[DEST]="$target_ip"

# Usage: add_history <hop> <character>
add_history() {
  local history="${hop_history[$1]}$2"
  (( $#history > RECENT_CHECKS )) && history="${history[-RECENT_CHECKS,-1]}"
  hop_history[$1]="$history"
}

# Usage: record_lost <hop>
record_lost() {
  (( hop_sent[$1] += 1 ))
  hop_last[$1]=""
  add_history $1 x
  csv_rows+=("$(( $1 == DEST ? route_length : $1 )),${hop_ip[$1]:-*},LOST,N/A")
}

# Usage: record_reply <hop> <address> <rtt>
record_reply() {
  local -i level=8 n=1 limit
  # RTT level of the history bars: fixed limits, so all hops can be compared.
  for limit in 5 10 20 40 80 150 300; do
    (( $3 < limit )) && { level=$n; break; }
    (( n += 1 ))
  done
  (( hop_recv[$1] == 0 || $3 < hop_min[$1] )) && hop_min[$1]=$3
  (( $3 > hop_max[$1] )) && hop_max[$1]=$3
  if [[ -n "${hop_last[$1]}" ]]; then
    (( hop_jitter[$1] += $3 > hop_last[$1] ? $3 - hop_last[$1] : hop_last[$1] - $3 ))
  fi
  (( hop_sent[$1] += 1, hop_recv[$1] += 1, hop_sum[$1] += $3 ))
  hop_last[$1]=$3
  add_history $1 $level
  csv_rows+=("$(( $1 == DEST ? route_length : $1 )),$2,REPLY,$3")
}

# Set REPLY to the loss percentage of a hop in the last checks.
recent_loss() {
  local history="${hop_history[$1]}"
  local lost="${history//[^x]/}"
  REPLY=$(( $#history ? 100.0 * $#lost / $#history : 0 ))
}

# Set REPLY to the color for a packet loss percentage.
loss_color() {
  if (( $1 == 0 )); then REPLY=$green
  elif (( $1 < LOSS_WARNING )); then REPLY=$yellow
  else REPLY=$red; fi
}

# ---- Probes ----------------------------------------------------------------
# Send one probe to each TTL of a range, all at the same time, and read the
# results until TIMEOUT_MS. Usage: send_probes <first ttl> <last ttl>
send_probes() {
  local -a fds words
  local -i ttl fd
  local -F deadline left
  local buffer chunk

  for (( ttl = $1; ttl <= $2; ttl++ )); do
    exec {fd}< <(exec "${trace_command[@]}" -f $ttl -m $ttl "$target_ip" 2>/dev/null)
    fds+=($fd)
  done
  deadline=$(( EPOCHREALTIME + TIMEOUT_MS / 1000.0 ))

  for (( ttl = $1; ttl <= $2; ttl++ )); do
    fd=$fds[ttl-$1+1]
    buffer=""
    result_ip[ttl]="" result_rtt[ttl]="" result_blocked[ttl]=0
    while true; do
      left=$(( deadline - EPOCHREALTIME ))
      (( left < 0 )) && left=0
      sysread -i $fd -t $left chunk || break
      buffer+="$chunk"
    done
    exec {fd}<&-

    # Result line: "ttl  address  rtt ms [!code]", or "ttl  *" if it was lost.
    for chunk in "${(f)buffer}"; do
      words=(${=chunk})
      if [[ "$words[1]" == $ttl && "$words[2]" == <0-255>.<0-255>.<0-255>.<0-255> ]] && is_number "$words[3]"; then
        result_ip[ttl]="$words[2]"
        result_rtt[ttl]="$words[3]"
        # "!H", "!N", "!X"...: a router says that it cannot reach the target.
        [[ "$words[5]" == !?* && "$words[2]" != "$target_ip" ]] && result_blocked[ttl]=1
      fi
    done
  done
}

# Set REPLY to the first TTL of the results where the target replied, or 0.
find_target() {
  local -i ttl
  REPLY=0
  for (( ttl = 1; ttl <= $1; ttl++ )); do
    [[ "$result_ip[ttl]" == "$target_ip" ]] && { REPLY=$ttl; return 0; }
  done
}

# ---- Route -----------------------------------------------------------------
# Compare the address of a hop with the known one. A new address must reply
# ROUTE_CONFIRM times in a row, or five times more if it alternates with the
# known one (load balancing). Usage: check_address <hop> <address>
check_address() {
  local -i needed=$ROUTE_CONFIRM
  if [[ -z "$hop_ip[$1]" ]]; then
    hop_ip[$1]="$2"
  elif [[ "$2" == "$hop_ip[$1]" ]]; then
    [[ -n "$hop_new_ip[$1]" ]] && hop_other_ips[$1]+=" $hop_new_ip[$1] "
    hop_new_ip[$1]="" hop_new_count[$1]=0 hop_away[$1]=0
  else
    if [[ "$2" != "$hop_new_ip[$1]" ]]; then
      [[ -n "$hop_new_ip[$1]" ]] && hop_other_ips[$1]+=" $hop_new_ip[$1] "
      hop_new_ip[$1]="$2" hop_new_count[$1]=0
    fi
    (( hop_new_count[$1] += 1, hop_away[$1] += 1 ))
    # A different address in the first rounds of a hop: they alternate.
    (( rounds <= hop_learn_until[$1] )) && [[ "$2" != "$hop_previous_ip[$1]" ]] && \
      hop_other_ips[$1]+=" $2 "
    [[ "$hop_other_ips[$1]" == *" $2 "* ]] && (( needed *= 5 ))
    # The second case is a change to addresses that alternate between them.
    if (( hop_new_count[$1] >= needed || hop_away[$1] >= ROUTE_CONFIRM * 5 )); then
      route_events+=("hop $1: $hop_ip[$1] -> $2")
      hop_previous_ip[$1]="$hop_ip[$1]"
      hop_ip[$1]="$2" hop_new_ip[$1]="" hop_new_count[$1]=0 hop_away[$1]=0 hop_other_ips[$1]=""
      hop_limited[$1]=0 hop_learn_until[$1]=$(( rounds + 10 ))
      reset_stats $1
    fi
  fi
}

# Update the number of hops to the target. A longer route is used at once, to
# show the new hops. A shorter one must be confirmed, like the addresses.
# Usage: check_length <ttl where the target replied>
check_length() {
  local -i ttl old=$route_length needed=$(( shorter_seen ? ROUTE_CONFIRM * 5 : ROUTE_CONFIRM ))
  if (( $1 >= old )); then
    (( shorter_count > 0 )) && shorter_seen=1
    shorter_count=0
    (( $1 == old )) && return 0
    for (( ttl = old > 0 ? old : MAX_HOPS; ttl < $1; ttl++ )); do clear_hop $ttl; done
  else
    (( shorter_count += 1 ))
    # In the first rounds, a lost probe can make the route look longer.
    (( shorter_count < needed && rounds > settle_round )) && return 0
    for (( ttl = $1; ttl < old; ttl++ )); do clear_hop $ttl; done
    shorter_count=0 shorter_seen=0
  fi
  route_length=$1
  if (( old == 0 )); then
    settle_round=$(( rounds + ROUTE_CONFIRM ))
  elif (( rounds > settle_round )); then
    length_event="$old -> $1 hops"
  fi
  return 0
}

# Join the changes of this round in one event. The hops of one route change can
# be confirmed in different rounds: it is counted and alerted only once.
report_route() {
  local text="" subtitle="Status: ROUTE CHANGED"
  if (( route_length && rounds == settle_round )); then
    add_event "Route found: $target ($target_ip) is $route_length ${${route_length:#1}:+hops}${${(M)route_length:#1}:+hop} away"
    route_logged=0
  fi
  if (( $#route_events )); then
    text="Route changed at $route_events[1]"
    (( $#route_events > 1 )) && text+=" (and $(( $#route_events - 1 )) more)"
    [[ -n "$length_event" ]] && text+=", $length_event"
  elif [[ -n "$length_event" ]]; then
    text="Route changed: $length_event"
  fi
  if [[ -n "$text" ]]; then
    if (( rounds - last_change_round <= 2 * ROUTE_CONFIRM )); then
      subtitle=""
    else
      (( route_changes += 1 ))
    fi
    last_change_round=$rounds
    add_event "$text" "$subtitle"
    route_logged=0
  fi
  # Save the full route once it is stable.
  if (( ! route_logged && route_length && rounds - last_change_round >= ROUTE_CONFIRM )); then
    local -a hops=()
    local -i ttl
    for (( ttl = 1; ttl < route_length; ttl++ )); do hops+=("${hop_ip[ttl]:-*}"); done
    log_event "Route: ${(j: > :)hops}${hops:+ > }$target_ip"
    route_logged=1
  fi
}

# ---- Round -----------------------------------------------------------------
# Probe all the hops once and update the statistics.
run_round() {
  local REPLY
  local -i ttl last reached hops blocked=0
  length_event="" route_events=() csv_rows=()
  (( rounds += 1 ))

  if (( route_length )); then
    last=$route_length
    send_probes 1 $last
    find_target $last; reached=$REPLY
    # Look further if there is a router where the target was, or from time to
    # time while the target does not reply.
    if (( ! reached && last < MAX_HOPS )) && {
         [[ -n "$result_ip[last]" && "$result_blocked[last]" == 0 ]] ||
         (( lost_in_a_row >= DOWN_AFTER && lost_in_a_row % 5 == 0 )) }; then
      send_probes $(( last + 1 )) $MAX_HOPS
      find_target $MAX_HOPS; reached=$REPLY
    fi
  else
    # Target not reached yet: try all the hops first, then only now and then.
    last=$MAX_HOPS
    (( rounds > 3 && rounds % 10 && last_hop + 2 < MAX_HOPS )) && last=$(( last_hop + 2 ))
    send_probes 1 $last
    find_target $last; reached=$REPLY
    if (( ! reached )); then
      for (( ttl = 1; ttl <= last; ttl++ )); do
        [[ -n "$result_ip[ttl]" ]] && (( ttl > last_hop )) && last_hop=$ttl
        (( result_blocked[ttl] )) && break
      done
    fi
  fi
  (( reached )) && check_length $reached

  # Intermediate hops.
  hops=$(( route_length ? route_length - 1 : last_hop ))
  for (( ttl = 1; ttl <= hops; ttl++ )); do
    (( reached && ttl >= reached )) && break
    if [[ -z "$result_ip[ttl]" ]] || (( blocked )); then
      record_lost $ttl
    else
      check_address $ttl "$result_ip[ttl]"
      record_reply $ttl "$result_ip[ttl]" $result_rtt[ttl]
      blocked=$result_blocked[ttl]
    fi
  done

  # Target.
  if (( reached )); then
    record_reply $DEST "$target_ip" $result_rtt[reached]
    lost_in_a_row=0
  else
    record_lost $DEST
    (( lost_in_a_row += 1 ))
  fi
}

# ---- Diagnosis -------------------------------------------------------------
# Find where the problem starts. Loss in one hop is only real if the next hops
# also have it: many routers limit the ICMP replies, but forward the traffic.
diagnose() {
  local REPLY line
  local -i ttl hops=$(( route_length ? route_length - 1 : last_hop )) start=0 good=0
  local -i since=$(( lost_in_a_row > 11 ? 10 : lost_in_a_row - 1 ))
  local -F target_loss loss
  local -a limited=()
  hop_note=() diagnosis_level=0

  if [[ "$state" != UP ]] && (( lost_in_a_row )); then
    # The first lost check does not count: it can be half good.
    (( since < 1 )) && since=1
    for (( ttl = hops; ttl >= 1; ttl-- )); do
      line="$hop_history[ttl]"
      (( $#line > since )) && line="${line[-since,-1]}"
      [[ "$line" == *[1-8]* ]] && { good=$ttl; break; }
    done
    diagnosis_level=$(( ${${state:#WAIT}:+1} + 1 ))
    if (( good )); then
      hop_note[$good]=last
      diagnosis="Target does not reply. Last hop that replies: $good ($hop_ip[good])"
    else
      diagnosis="No hop replies. Check the local network"
    fi
    return 0
  fi

  recent_loss $DEST; target_loss=$REPLY
  (( target_loss >= LOSS_WARNING )) && start=$DEST
  for (( ttl = hops; ttl >= 1; ttl-- )); do
    [[ "$hop_history[ttl]" == *[1-8]* ]] || continue   # Silent hop: no information.
    recent_loss $ttl; loss=$REPLY
    if (( start && ! good )); then
      # Real loss never gets smaller in the next hops.
      if (( loss < target_loss / 2 )); then good=$ttl
      elif (( loss <= target_loss * 1.4 && hop_limited[ttl] < 10 )); then start=$ttl; continue; fi
    fi
    if (( loss >= LOSS_WARNING )); then
      limited=($ttl $limited)
      hop_note[$ttl]=limit
      # Remember it: its loss says nothing if the target has a problem later.
      line="${hop_history[ttl]//[^x]/}"
      (( target_loss == 0 && $#line >= 3 )) && (( hop_limited[ttl] += 1 ))
    fi
  done

  if (( start )); then
    diagnosis_level=$(( target_loss >= LOSS_ALERT ? 2 : 1 ))
    printf -v diagnosis 'Loss to the target: %.0f%%. ' $target_loss
    if (( start == DEST )); then diagnosis+="It seems to start at the target"
    else diagnosis+="It seems to start at hop $start ($hop_ip[start])"; fi
    hop_note[$start]=start
  elif (( $#limited )); then
    diagnosis="Target is fine. Loss only at hop ${(j:, :)limited}: probably limits ICMP"
  else
    diagnosis="No problems found"
  fi
}

# Update the state of the target and create its events.
update_state() {
  local REPLY now
  local -i seconds
  if (( lost_in_a_row == 0 )); then
    if [[ "$state" == DOWN ]]; then
      if (( ever_up )); then
        seconds=$(( EPOCHSECONDS - down_since ))
        printf -v now '%02d:%02d:%02d' $(( seconds / 3600 )) $(( seconds % 3600 / 60 )) $(( seconds % 60 ))
        add_event "Connection restored with $target after $now" "Status: ONLINE"
      else
        add_event "$target replies now" "Status: ONLINE"
      fi
      # The checks lost in the outage are not a new problem.
      loss_check_from=$(( rounds + RECENT_CHECKS ))
    fi
    state=UP ever_up=1
  elif (( lost_in_a_row == 1 )); then
    down_since=$EPOCHSECONDS
  fi
  if (( lost_in_a_row >= DOWN_AFTER )) && [[ "$state" != DOWN ]]; then
    state=DOWN high_loss=0
    diagnose
    if (( ever_up )); then
      (( outages += 1 ))
      add_event "Connection lost with $target. $diagnosis" "Status: OFFLINE"
    else
      add_event "No reply from $target. It is down or blocks $PROBE probes" "Status: OFFLINE"
    fi
  fi
  diagnose

  # High loss: needs some checks first, and ends at half of the limit.
  [[ "$state" == UP ]] && (( $#hop_history[DEST] >= 10 || $#hop_history[DEST] == RECENT_CHECKS )) || return 0
  recent_loss $DEST
  if (( ! high_loss && REPLY >= LOSS_ALERT && rounds >= loss_check_from )); then
    high_loss=1
    add_event "High packet loss. $diagnosis" "Status: HIGH LOSS"
  elif (( high_loss && REPLY < LOSS_ALERT / 2.0 )); then
    high_loss=0
    add_event "Packet loss to $target is back to normal" "Status: ONLINE"
  fi
}

# ---- Terminal --------------------------------------------------------------
# True if the panel can be drawn now: enabled and running in foreground.
panel_active() {
  (( panel_enabled )) || return 1
  local -a groups
  groups=($(ps -o pgid=,tpgid= -p $$ 2>/dev/null))
  (( $#groups != 2 )) || [[ "$groups[1]" == "$groups[2]" ]]
}

# Read the window size. Scripts do not get COLUMNS and LINES updated by Zsh.
update_size() {
  local -a size
  size=($(stty size <&$tty_fd 2>/dev/null))
  [[ "$size[1]" == <1-> ]] && term_rows=$size[1] || term_rows=24
  [[ "$size[2]" == <1-> ]] && term_columns=$size[2] || term_columns=80
}

# Leave the terminal in its normal state (line wrap on, cursor visible).
finish() {
  (( panel_enabled )) && print -n $'\e[?7h\e[?25h\e[?2026l'
  log_event "Stopped after $rounds rounds. Outages: $outages. Route changes: $route_changes"
  exit $1
}

# ---- Live panel ------------------------------------------------------------
# Set REPLY to the table row of a hop. Uses the column widths of render.
hop_row() {
  local host color_loss color_total bar number text note="" graph=""
  local last="-" avg="-" max="-" loss="-" total="-" base=""
  local -i n
  if (( $1 == DEST )); then
    host="$target" base="$bold"
    number=$(( route_length )); (( number )) || number="?"
  else
    host="${hop_ip[$1]:-* * *}" number=$1
  fi
  (( $#host > host_width )) && host="${host[1,host_width-3]}..."

  if (( hop_recv[$1] )) || [[ "$hop_history[$1]" == *[1-8]* ]] || (( $1 == DEST )); then
    recent_loss $1
    loss_color $REPLY; color_loss=$REPLY
    recent_loss $1
    printf -v loss '%.0f%%' $REPLY
    REPLY=$(( hop_sent[$1] ? 100.0 * (hop_sent[$1] - hop_recv[$1]) / hop_sent[$1] : 0 ))
    printf -v total '%.0f%%' $REPLY
    loss_color $REPLY; color_total=$REPLY
    # Loss that does not reach the target is not a problem.
    [[ "$hop_note[$1]" == limit ]] && color_loss=$dim color_total=$dim
    [[ -n "$hop_last[$1]" ]] && printf -v last '%.1f' $hop_last[$1]
    if (( hop_recv[$1] )); then
      printf -v avg '%.1f' $(( hop_sum[$1] / hop_recv[$1] ))
      printf -v max '%.1f' $hop_max[$1]
    fi
    text="${hop_history[$1]}"
    (( $#text > graph_width )) && text="${text[-graph_width,-1]}"
    for (( n = 1; n <= $#text; n++ )); do
      case "$text[n]" in
        x) bar="${red}$lost_mark" ;;
        [1-5]) bar="${green}${levels[$text[n]]}" ;;
        [67]) bar="${yellow}${levels[$text[n]]}" ;;
        *) bar="${red}${levels[$text[n]]}" ;;
      esac
      graph+="$bar"
    done
    graph+="$reset${(l:$((graph_width - $#text)):: :)}"
    case "$hop_note[$1]" in
      start) note="${red}< starts here$reset" ;;
      last) note="${yellow}< last reply$reset" ;;
      limit) note="${dim}limits ICMP$reset" ;;
    esac
  else
    base="$dim" color_loss="$dim" color_total="$dim"
    graph="${dim}${(r:$graph_width:: :):-no reply}$reset"
  fi
  [[ "$hop_note[$1]" == start ]] && base="$bold$red"

  printf -v REPLY '%s%2s %s%s%s%5s%s' "$dim" "$number" "$reset$base" "${(r:$host_width:: :)host}" \
    "$reset$color_loss" "$loss" "$reset"
  (( full )) && REPLY+="${color_total}${(l:6:: :)total}$reset"
  REPLY+="${(l:7:: :)last}${(l:7:: :)avg}"
  (( full )) && REPLY+="${(l:7:: :)max}"
  (( graph_width )) && REPLY+="  $graph"
  (( note_width )) && REPLY+=" $note"
  return 0
}

# Print the events and redraw the panel below them.
# Usage: render [event ...]
# To avoid flicker, the old panel is overwritten in place (never erased first)
# and everything is sent to the terminal in a single write.
render() {
  if ! panel_active; then
    (( $# )) && print -rl -- "$@"
    panel_lines=0
    return 0
  fi
  update_size

  local REPLY color_state=$yellow color_total color_recent line part frame header
  local now="no reply" stats="N/A" lost_mark="x"
  local -i elapsed=$(( EPOCHSECONDS - start_time )) i ttl hidden=0 room full=0 box width
  local -i host_width graph_width note_width=0 sent=$hop_sent[DEST] recv=$hop_recv[DEST]
  local -F loss_total=$(( 100.0 * (sent - recv) / sent )) loss_recent
  local -a tint=("${logo_up[@]}") info=() rows=() levels=(1 2 3 4 5 6 7 8) lines=()

  (( utf8 )) && levels=("${bars[@]}") lost_mark="×"
  case "$state" in
    UP) color_state=$green ;;
    DOWN) color_state=$red tint=("${logo_down[@]}") ;;
  esac
  [[ -n "$hop_last[DEST]" ]] && printf -v now '%.1f ms' $hop_last[DEST]
  recent_loss $DEST; loss_recent=$REPLY
  loss_color $loss_total;  color_total=$REPLY
  loss_color $loss_recent; color_recent=$REPLY

  # Statistics of the target: one entry per panel line.
  local host="$target"
  (( $#host > 32 )) && host="${host[1,29]}..."
  printf -v part '%s%-4s%s %s%s%s   %s' "${color_state}${bold}" "$state" "$reset" \
    "$bold" "$host" "$reset" "$now"
  info+=("$part")
  printf -v part '%sTime%s   %02d:%02d:%02d  %sInterval%s %ss  %sOutages%s %d  %sReroutes%s %d' \
    "$dim" "$reset" $(( elapsed / 3600 )) $(( elapsed % 3600 / 60 )) $(( elapsed % 60 )) \
    "$dim" "$reset" "$interval" "$dim" "$reset" $outages "$dim" "$reset" $route_changes
  info+=("$part")
  printf -v part '%sLoss%s   %s%.1f%%%s total (%d/%d)   %s%.1f%%%s last %d' "$dim" "$reset" \
    "$color_total" $loss_total "$reset" $(( sent - recv )) $sent \
    "$color_recent" $loss_recent "$reset" $#hop_history[DEST]
  info+=("$part")
  (( recv )) && printf -v stats '%.1f min  %.1f avg  %.1f max  %.1f jitter (ms)' \
    $hop_min[DEST] $(( hop_sum[DEST] / recv )) $hop_max[DEST] \
    $(( recv > 1 ? hop_jitter[DEST] / (recv - 1) : 0 ))
  info+=("${dim}RTT${reset}    $stats")

  # Hops to show. The full panel has 12 more lines, and the compact one 7. If
  # the window is too low for the compact one, the first hops are hidden.
  for (( ttl = 1; ttl <= (route_length ? route_length - 1 : last_hop); ttl++ )); do rows+=($ttl); done
  rows+=($DEST)
  (( term_columns >= 80 && utf8 && $#rows + 12 < term_rows )) && full=1
  room=$(( term_rows - 8 ))
  (( room < 1 )) && room=1
  if (( ! full && $#rows > room )); then
    hidden=$(( $#rows - room ))
    rows=("${(@)rows[hidden+1,-1]}")
  fi

  # Column widths. A wide window also has a column for the notes.
  if (( full )); then
    box=$(( term_columns < 110 ? term_columns : 110 ))
    (( box >= 96 )) && note_width=14
    width=$(( box - 41 - note_width ))                  # Host and history.
    graph_width=$(( RECENT_CHECKS < 40 ? RECENT_CHECKS : 40 ))
    (( graph_width > width - 19 )) && graph_width=$(( width - 19 ))
    host_width=$(( width - graph_width ))
  else
    box=$(( term_columns < 80 ? term_columns - 1 : 79 ))
    width=$(( box - 25 ))
    graph_width=$(( RECENT_CHECKS < 20 ? RECENT_CHECKS : 20 ))
    (( graph_width > width - 16 )) && graph_width=$(( width - 16 ))
    (( graph_width < 5 )) && graph_width=0
    host_width=$(( width - graph_width ))
    (( host_width < 8 )) && host_width=8
    (( host_width > 32 )) && host_width=32
  fi
  printf -v header ' # %s%5s' "${(r:$host_width:: :):-Host}" "Loss"
  (( full )) && header+=" Total"
  header+="   Last    Avg"
  (( full )) && header+="    Max"
  (( graph_width >= 8 )) && header+="  History"
  local diagnosis_color=${${(s: :):-$green $yellow $red}[diagnosis_level+1]}

  if (( full )); then
    # Full panel: logo and statistics, table of hops, diagnosis and footer.
    local side="${gray}│${reset}"
    local border=$'\e['"${box}G${side}"
    lines+=("${gray}╭${(l:21::─:)}┬${(l:$((box - 24))::─:)}╮${reset}")
    for i in 1 2 3 4; do
      line="$info[i]"
      (( i == 1 )) && line="${color_state}●${reset} $line"
      lines+=("${side} ${tint[i]}${logo[i]}${reset} ${side} ${line}${border}")
    done
    lines+=("${gray}├${(l:21::─:)}┴${(l:$((box - 24))::─:)}┤${reset}")
    lines+=("${side} ${dim}${header}${reset}${border}")
    for ttl in $rows; do
      hop_row $ttl
      lines+=("${side} ${REPLY}${border}")
    done
    lines+=("${gray}├${(l:$((box - 2))::─:)}┤${reset}")
    lines+=("${side} ${diagnosis_color}${diagnosis[1,box-4]}${reset}${border}")
    lines+=("${gray}├${(l:$((box - 2))::─:)}┤${reset}")
    # Footer: version and author on the left, source code URL on the right.
    line="${side} ${APP_NAME} v${APP_VERSION} ${dim}· ©${reset} ${APP_AUTHOR}"
    line+=$'\e['"$(( box - $#APP_URL - 1 ))G${logo_up[3]}${APP_URL}${reset}${border}"
    lines+=("$line")
    lines+=("${gray}╰${(l:$((box - 2))::─:)}╯${reset}")
  else
    # Compact panel: small window or no UTF-8 support.
    lines+=("${dim}${(r:$box::-:):--- Live Trace }${reset}")
    for line in "${info[@]}"; do lines+=(" $line"); done
    (( hidden )) && header+="  ($hidden hidden)"
    lines+=("${dim}${header}${reset}")
    for ttl in $rows; do
      hop_row $ttl
      lines+=("$REPLY")
    done
    lines+=(" ${diagnosis_color}${diagnosis[1,box-1]}${reset}")
  fi

  # Start a synchronized update (ignored by terminals without support), hide
  # the cursor, and go back to the first line of the old panel.
  frame=$'\e[?2026h\e[?25l\r'
  (( panel_lines )) && frame+=$'\e['"${panel_lines}A"

  # Events. Each one clears what is left of the old line under it.
  for line in "$@"; do
    frame+="${eol}${line}"
    (( $#line % term_columns )) && frame+="$eol"
    frame+=$'\n'
  done

  # Line wrap is disabled while drawing, so every panel row uses one line.
  frame+=$'\e[?7l'
  for line in "${lines[@]}"; do frame+="${eol}${line}"$'\n'; done

  # Clear anything below, restore wrap and cursor, end the synchronized update.
  frame+=$'\e[J\e[?7h\e[?25h\e[?2026l'

  syswrite -- "$frame"
  panel_lines=$#lines
}

# =============================================================================
# Main loop
# =============================================================================

trap 'finish 130' INT
trap 'finish 143' TERM
trap 'finish 129' HUP

echo "$APP_NAME - Monitoring the route to: $target ($target_ip)..."
echo ""
log_event "Monitoring the route to $target ($target_ip) every $interval seconds with $PROBE probes"

typeset -i route_logged=1
typeset -F round_start pause
length_event=""

while true; do
  round_start=$EPOCHREALTIME
  events=()
  run_round
  report_route
  update_state
  render "${events[@]}"
  log_round

  pause=$(( interval - (EPOCHREALTIME - round_start) ))
  (( pause > 0 )) && sleep $pause
done
