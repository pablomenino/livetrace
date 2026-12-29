# Changelog

## [1.0.0] - 2026-12-27

First version.

### Added

- Continuous traceroute to a host, with all the hops probed at the same time using ICMP or UDP.
- Live panel with the packet loss, RTT and recent history of each hop, and a compact panel for small windows or terminals without UTF-8.
- Diagnosis of where the packet loss starts, ignoring the routers that only limit their ICMP replies.
- Detection of route changes, without reporting load balancing as a change.
- Events for outages, high packet loss and route changes.
- Plain text log of the events and routes, and CSV log of every check of every hop.
- Desktop notifications and sound on events (macOS).
- Configuration file `livetrace.cfg`, and the `-c`, `-h` and `-v` options.
