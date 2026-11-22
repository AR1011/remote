#!/bin/bash
# Runs ON the host (scripts/deploy-host.sh pipes it through `ssh HOST bash -s`), after the new plist is in place.
# Starts the LaunchAgent dev.remote.rhost and waits for its pidfile and port 7878, then up to 20 s for the helper to
# log "permissions: screen recording=true accessibility=true". If it doesn't, a permission is missing on the host:
# it prints the permissions line and exits 5 (the helper keeps running).
LABEL=dev.remote.rhost
DOM=gui/$(id -u)
L=~/Library/LaunchAgents/$LABEL.plist
LOG=~/remote-dev/rhost.log
n=$(wc -l < "$LOG" 2>/dev/null || echo 0)
plutil -lint -s "$L" && launchctl bootstrap "$DOM" "$L" || { echo 'ERROR: launchctl bootstrap failed' >&2; exit 4; }
for i in $(seq 1 30); do [ -f ~/remote-dev/rhost.pid ] && lsof -nP -t -iTCP:7878 -sTCP:LISTEN >/dev/null 2>&1 && break; /bin/sleep 0.3; done
ok=0
for i in $(seq 1 40); do
  tail -n +$((n + 1)) "$LOG" 2>/dev/null | grep -q 'permissions: screen recording=true accessibility=true' && { ok=1; break; }
  /bin/sleep 0.5
done
lp=$(launchctl print "$DOM/$LABEL" 2>/dev/null | awk '/^\tpid = /{print $3}')
echo pid=$(cat ~/remote-dev/rhost.pid 2>/dev/null) launchd=$lp listen=$(lsof -nP -t -iTCP:7878 -sTCP:LISTEN 2>/dev/null | tr '\n' ' ')
if [ $ok = 0 ]; then
  echo "ERROR: Remote Host did not log both permissions within 20 s (grant Screen Recording to Remote and Accessibility to Remote Host on this Mac)" >&2
  tail -n +$((n + 1)) "$LOG" 2>/dev/null | grep 'permissions:' >&2
  exit 5
fi
