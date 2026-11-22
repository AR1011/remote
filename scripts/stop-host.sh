#!/bin/bash
# Stop rhost on the host Mac (launchd job dev.remote.rhost) and remove the LaunchAgent,
# so it is not restarted, not even at the next login. scripts/deploy-host.sh installs it again.
H=${RHOST:-$(cat ~/.rremote-host 2>/dev/null)}; : "${H:?set RHOST=<host address>, or put it in ~/.rremote-host}"
cd "$(dirname "$0")/.."
ssh "$H" 'bash -s' < scripts/host-stop-remote.sh; st=$?
ssh "$H" 'rm -f ~/Library/LaunchAgents/dev.remote.rhost.plist'
exit $st
