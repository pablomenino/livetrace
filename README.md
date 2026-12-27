# Live Trace

Traceroute monitor for the terminal with a live panel. It probes every hop to a host at the same time, again and again, and shows the packet loss, RTT and recent history of each one. It also tells you where a problem starts, detects route changes, saves logs and alerts you when something happens.

It is the companion of [Live Ping](https://github.com/pablomenino/liveping).

![Live Trace while the target is up](images/livetrace-up.png)

The logo turns red while the target does not reply, and the panel shows the last hop that does:

![Live Trace while the target is down](images/livetrace-down.png)

## Features

- **Live panel** with one row per hop: packet loss, RTT and a graph of the last checks.
- **Diagnosis** of where the packet loss starts, ignoring the routers that only limit their ICMP replies.
- **Route changes:** new addresses in a hop, or a longer or shorter route. Load balancing is not reported as a change.
- **Events** above the panel: outages, high packet loss and route changes.
- **Logs** of the events as plain text, and of every check of every hop as CSV.
- **Desktop notification and sound** on events (macOS).
- **Configuration file** for the default values.

## Requirements

- **Zsh** 5.3 or later (included in macOS)
- **traceroute** (included in macOS), **ps** and **stty**
- A terminal with UTF-8, 80 columns, and 13 lines more than the number of hops for the full panel. Otherwise, a compact panel is shown.

It does not need `sudo` on macOS. On Linux, install the `traceroute` package. Depending on the system, ICMP probes may need root: use `PROBE=udp` if they fail.

Notifications and sounds only work on macOS. On other systems they are skipped. Only IPv4 is supported.

## Installation

```bash
git clone https://github.com/pablomenino/livetrace.git
cd livetrace
./livetrace.sh
```

To run it as `livetrace` from any directory, add an alias to your `~/.zshrc`, with the path where you cloned it:

```bash
alias livetrace="$HOME/livetrace/livetrace.sh"
```

A symbolic link in a directory of your `PATH` also works. The script still finds the `livetrace.cfg` in its real directory.

> Live Trace is a Zsh script. Run it directly, not with `sh` or `bash`.

## Usage

```
livetrace.sh [-c FILE] [target] [interval]
```

| Argument | Description |
|---|---|
| `target` | Host to monitor: name or IPv4 address |
| `interval` | Time between rounds in seconds |
| `-c FILE` | Use another configuration file |
| `-h` | Show help |
| `-v` | Show version |

```bash
./livetrace.sh                  # Use the values in livetrace.cfg
./livetrace.sh github.com       # Monitor another host
./livetrace.sh github.com 5     # One round every 5 seconds
./livetrace.sh -c office.cfg    # Use another configuration file
./livetrace.sh github.com 5 &   # Run in background
```

Press `Ctrl+C` to stop. The last panel stays on screen as a summary.

The panel is hidden when running in background or when the output is redirected: only the events are printed. The name of the target is resolved once, when it starts.

## Configuration

The default values are in `livetrace.cfg`, next to the script. The command line arguments have priority over it.

| Variable | Default | Description |
|---|---|---|
| `TARGET` | `8.8.8.8` | Host to monitor |
| `INTERVAL` | `2` | Time between rounds (seconds) |
| `TIMEOUT_MS` | `1000` | Time to wait for the replies of a round (milliseconds) |
| `MAX_HOPS` | `30` | Maximum number of hops to look for the target |
| `PROBE` | `icmp` | Type of probe: `icmp` or `udp` |
| `TRACEROUTE_OPTIONS` | | Extra options for `traceroute`, for example `-i en0` |
| `SHOW_PANEL` | `yes` | Show the live panel |
| `RECENT_CHECKS` | `20` | Checks used for the recent loss and the history |
| `LOSS_WARNING` | `5` | Loss is yellow below this percentage, and red from it up |
| `DOWN_AFTER` | `3` | Lost checks in a row to set the target as DOWN |
| `LOSS_ALERT` | `20` | Recent loss (percentage) that creates a high loss event |
| `ROUTE_CONFIRM` | `3` | Replies in a row to confirm a route change |
| `LOG_ENABLED` | `yes` | Write the log files |
| `LOG_CSV` | `yes` | Also write every check of every hop to a CSV file |
| `LOG_DIR` | `$HOME/Syslog/livetrace` | Directory for the log files |
| `NOTIFICATIONS` | `yes` | Desktop notification on events (macOS) |
| `SOUND` | `yes` | Play a sound on events (macOS) |
| `SOUND_FILE` | `/System/Library/Sounds/Glass.aiff` | Sound to play |

The configuration file is loaded as shell code, so only use files that you trust.

## Panel

| Field | Description |
|---|---|
| **WAIT / UP / DOWN** | State of the target. It is DOWN after `DOWN_AFTER` lost checks in a row |
| **Outages** | Times that the target went from UP to DOWN |
| **Reroutes** | Route changes. Changes in several hops close in time count as one |
| **Loss** (table) | Packet loss of the hop in the last checks |
| **Total** | Packet loss of the hop since it started, or since its address changed |
| **Last, Avg, Max** | RTT in milliseconds |
| **History** | Last checks, the newest on the right. `×` is a lost one |

The height of each bar is the RTT, with the same limits for all the hops:

| Bar | ▁ | ▂ | ▃ | ▄ | ▅ | ▆ | ▇ | █ |
|---|---|---|---|---|---|---|---|---|
| RTT below (ms) | 5 | 10 | 20 | 40 | 80 | 150 | 300 | - |

Bars are green up to 80 ms, yellow up to 300 ms, and red from there.

### How to read the loss

Many routers limit the ICMP replies that they send, but forward the traffic normally. If a hop loses packets and the target does not, there is no problem: the row is marked as `limits ICMP`. The loss is real when it continues in all the next hops up to the target.

The diagnosis is an estimate. Replies can also be lost on the way back, which may use another route.

A hop with `* * *` never replies. This is normal in many networks.

## Logs

Each run creates two files in `LOG_DIR`, with the date, time and target in the name.

Plain text, with the events and the full route each time that it changes:

```
2026/12/27 15:36:22 - Route found: www.example.com (203.0.113.50) is 6 hops away
2026/12/27 15:36:22 - Route: 192.168.1.1 > 100.64.0.1 > 10.20.0.1 > * > 198.51.100.9 > 203.0.113.50
```

CSV, with one row per hop and round:

```
date,time,round,hop,host,status,rtt
2026/12/27,15:31:30,86,2,100.64.0.1,REPLY,10.100
2026/12/27,15:31:30,86,3,10.20.0.1,LOST,N/A
```

The CSV file grows about 20 to 25 MB per day with 10 hops and a round every 2 seconds. Use `LOG_CSV=no` if you do not need it.

## License

Copyright © 2026 Pablo Meniño

Live Trace is free software, licensed under the [GNU General Public License v3.0](LICENSE). It comes with no warranty.
