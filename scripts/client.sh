#!/bin/bash
# Launch Remote via LaunchServices (so permission prompts name Remote). Args go to the Remote executable: none for
# the UI, or session flags (--pair <host device ID> --host …; the Mac must be paired first, see `Remote --pairs list`).
# Log: ~/Library/Logs/rclient.log
cd "$(dirname "$0")/.."
open -n build/Remote.app --stdout ~/Library/Logs/rclient.log --stderr ~/Library/Logs/rclient.log --args "$@"
