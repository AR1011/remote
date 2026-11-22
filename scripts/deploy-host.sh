#!/bin/bash
# Copy build/Remote.app to the host Mac and (re)start its nested helper (Remote Host.app/Contents/MacOS/rhost) as the
# per-user LaunchAgent dev.remote.rhost in the GUI session. Args are passed to rhost; RHOST_ENV may hold several
# space-separated K=V pairs for its environment. The agent declares the Mach service dev.remote.host.xpc, so the UI
# on that Mac talks to it; while the agent's plist exists, the UI shows hosting as "Managed by the dev LaunchAgent"
# (scripts/host-plist.py).
# launchd restarts rhost when it crashes (KeepAlive SuccessfulExit=false; a clean exit, e.g. SIGTERM, is not
# restarted), and the new one restores its virtual displays (DisplayPool.restore). scripts/stop-host.sh stops it and
# removes the agent; while deployed, the agent also starts rhost at login. Logs: ~/remote-dev/rhost.log (appended).
# Exits 5 if the helper doesn't log its Screen Recording and Accessibility grants within 20 s
# (scripts/host-start-remote.sh). Clients connect only once paired with that Mac (docs/PAIRING.md).
set -euo pipefail
H=${RHOST:-$(cat ~/.rremote-host 2>/dev/null)}; : "${H:?set RHOST=<host address>, or put it in ~/.rremote-host}"
LABEL=dev.remote.rhost
cd "$(dirname "$0")/.."
[ -d build/Remote.app ] || { echo "no build/Remote.app: run scripts/bundle.sh" >&2; exit 2; }
# Stop the owned rhost (the launchd job); refuses (exit 3) if 7878 is held by another rhost.
ssh "$H" 'mkdir -p ~/remote-dev ~/Library/LaunchAgents; bash -s' < scripts/host-stop-remote.sh >&2
rsync -a --delete build/Remote.app/ "$H:remote-dev/Remote.app/"
HHOME=$(ssh "$H" 'echo $HOME')
PLIST=$(mktemp -t rhost-plist); trap 'rm -f "$PLIST"' EXIT
python3 scripts/host-plist.py "$PLIST" "$HHOME" "$@"
scp -q "$PLIST" "$H:Library/LaunchAgents/$LABEL.plist"
ssh "$H" 'bash -s' < scripts/host-start-remote.sh
