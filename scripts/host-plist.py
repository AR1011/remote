#!/usr/bin/env python3
"""Write the dev LaunchAgent plist that runs the nested rhost (scripts/deploy-host.sh; also local test jobs).

usage: host-plist.py OUT HOME [RHOST ARGS...]
env:   RHOST_ENV  space-separated K=V pairs added to rhost's environment
       LABEL      job label (default dev.remote.rhost)
       APP        Remote.app path (default HOME/remote-dev/Remote.app)
       DEVDIR     log, pidfile and working directory (default HOME/remote-dev)
The job: RHOST_LAUNCHD=1, RHOST_PIDFILE=DEVDIR/rhost.pid, the Mach service
dev.remote.host.xpc (the UI's XPC), KeepAlive on a crash, logs appended to DEVDIR/rhost.log.
"""
import os
import plistlib
import sys

out, home, args = sys.argv[1], sys.argv[2], sys.argv[3:]
label = os.environ.get("LABEL", "dev.remote.rhost")
app = os.environ.get("APP", home + "/remote-dev/Remote.app")
devdir = os.environ.get("DEVDIR", home + "/remote-dev")
envd = {
    "RHOST_LAUNCHD": "1",              # rhost: started by launchd (main.swift)
    "RHOST_PIDFILE": devdir + "/rhost.pid",
}
for kv in os.environ.get("RHOST_ENV", "").split():
    k, _, v = kv.partition("=")
    envd[k] = v
log = devdir + "/rhost.log"
p = {
    "Label": label,
    "AssociatedBundleIdentifiers": ["dev.remote.rhost"],
    "ProgramArguments": [app + "/Contents/Library/LoginItems/Remote Host.app/Contents/MacOS/rhost"] + args,
    "EnvironmentVariables": envd,
    "MachServices": {"dev.remote.host.xpc": True},
    "WorkingDirectory": devdir,
    "StandardOutPath": log, "StandardErrorPath": log,
    "RunAtLoad": True,
    "KeepAlive": {"SuccessfulExit": False},
    "ThrottleInterval": 5,
    "ExitTimeOut": 20,   # SIGTERM teardown before launchd sends SIGKILL
    "LimitLoadToSessionType": "Aqua",
    "ProcessType": "Interactive",
}
with open(out, "wb") as f:
    plistlib.dump(p, f)
