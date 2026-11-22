#!/bin/bash
# Runs ON the host (scripts/deploy-host.sh and scripts/stop-host.sh pipe it through `ssh HOST bash -s`).
# Stops the rhost this tooling owns: the LaunchAgent job dev.remote.rhost (bootout: SIGTERM, no respawn).
# Exits 3 if port 7878 is still held afterwards (an rhost not started by these scripts).
LABEL=dev.remote.rhost
DOM=gui/$(id -u)
if launchctl print "$DOM/$LABEL" >/dev/null 2>&1; then
  launchctl bootout "$DOM/$LABEL" 2>/dev/null || true
  for i in $(seq 1 100); do launchctl print "$DOM/$LABEL" >/dev/null 2>&1 || break; /bin/sleep 0.2; done
  echo "stopped launchd job $LABEL"
fi
# An rhost not started by these scripts keeps port 7878 and the virtual displays; a new one would then fail
# silently. Refuse instead of producing a broken host.
for i in 1 2 3 4 5 6 7 8 9 10; do o=$(lsof -nP -t -iTCP:7878 -sTCP:LISTEN 2>/dev/null); [ -z "$o" ] && break; /bin/sleep 0.3; done
if [ -n "$o" ]; then
  echo "ERROR: port 7878 still held by pid(s) $o (not launchd job $LABEL): $(ps -o lstart=,command= -p $o)" >&2
  exit 3
fi
exit 0
