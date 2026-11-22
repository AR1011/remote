#!/bin/bash
# Repeatable streaming benchmark against the host. Redeploys rhost with an animated test window on each virtual
# display, runs a headless client, and appends the last client + host stats lines per case to OUT.
#   scripts/bench.sh OUT                 run the default cases
#   CASES="name|host args|client args" scripts/bench.sh OUT   (one case per line)
#   RHOST_ENV="K=V K2=V2" passes env to rhost; PROBES=N sets the probe count (default 100).
#   With RHOST_TRACE=1 in RHOST_ENV, the host-side probe timeline medians are appended per case.
#   WINDOWED=1 runs the client in windows (through LaunchServices, so TCC prompts name Remote) instead of
#   --headless; add e.g. "--fullscreen --presenter metal --duration 60" to the client args (always cap windowed
#   cases with --duration: open -W waits for the client to exit).
# The client gets --bitrate 60 ahead of the case's args (a later --bitrate wins): the session's own default now
# depends on the path, and bench numbers must stay comparable.
# Leaves the host running with --test-window; redeploy without it afterwards (scripts/deploy-host.sh).
# The client connects as a paired session: --pair RPAIR if set, else the device ID of the pair record (from
# `Remote --pairs list`) whose addresses include the host address, else of the only pair record. Pair first.
# Client stats: per display fps, Mbps, enc/net/dec/total median/p95 ms (total = capture -> on screen).
# Host stats: fps, tiles/group, encode ms, captures, held (backpressure), SCK complete/idle frames; the admitted line
# with the negotiated TLS suite (0xCCAC ECDHE-PSK ChaCha20, the default; 0x00A8 PSK AES-GCM with REMOTE_TLS_FS=0 on both
# ends: REMOTE_TLS_FS=0 RHOST_ENV="REMOTE_TLS_FS=0" scripts/bench.sh OUT).
set -u
cd "$(dirname "$0")/.."
OUT=${1:?usage: bench.sh OUT}; : > "$OUT"
H=${RHOST:-$(cat ~/.rremote-host 2>/dev/null)}; : "${H:?set RHOST=<host address>, or put it in ~/.rremote-host}"
PAIR=${RPAIR:-$(build/Remote.app/Contents/MacOS/Remote --pairs list 2>/dev/null | python3 -I -c '
import json, sys
h = sys.argv[1].lower().rstrip(".")
recs = json.load(sys.stdin)
def hosts(r):
    return {a["host"].lower().rstrip(".") for a in r.get("addresses", []) + [r.get("lastAddress") or {"host": ""}]}
m = [r for r in recs if h in hosts(r)] or (recs if len(recs) == 1 else [])
if len(m) == 1: print(m[0]["peerDeviceID"])
' "$H" 2>/dev/null)}
[ -n "$PAIR" ] || { echo "bench: no single pair record for $H. Pair this Mac with it in Remote, or set RPAIR=<host device ID> (see: build/Remote.app/Contents/MacOS/Remote --pairs list)" >&2; exit 2; }
TWO="--displays 2 --size 1920x1080@2 --hz 120 --duration 12"
DEFAULT_CASES="two_displays_busy|--test-window|$TWO
one_display_busy|--test-window|--displays 1 --size 1920x1080@2 --hz 120 --duration 12
probe_input_to_photon|--test-window|--displays 1 --size 1920x1080@2 --hz 120 --probe ${PROBES:-100}
noise_worst_case|--test-noise|--displays 1 --size 1920x1080@2 --hz 60 --duration 10"
# Host side, this run only (rhost.log is appended across runs).
HOSTQ='n=$(grep -n "rhost listening" ~/remote-dev/rhost.log | tail -1 | cut -d: -f1)
tail -n +${n:-1} ~/remote-dev/rhost.log > ~/remote-dev/run.log
grep -E "stats: d0" ~/remote-dev/run.log | tail -2
grep -E "^\[[0-9.]*\] admitted" ~/remote-dev/run.log | tail -1
grep -E "error|fail" ~/remote-dev/run.log | grep -v "set .* failed" | tail -3
grep -E "set .* failed" ~/remote-dev/run.log | sed "s/encoder [0-9]*: //" | sort -u | head -3
if grep -q "locked=true" ~/remote-dev/run.log && ! grep -q "locked=false" ~/remote-dev/run.log; then echo "WARNING: host LOCKED, numbers invalid"; fi'
while IFS='|' read -r name hargs cargs; do
  [ -z "$name" ] && continue
  # stdin from /dev/null everywhere: ssh would otherwise swallow the remaining case lines.
  if ! RHOST_ENV="${RHOST_ENV:-}" scripts/deploy-host.sh $hargs >/dev/null 2>"$OUT.err" </dev/null; then
    echo "[$name] DEPLOY FAILED: $(tail -1 "$OUT.err")" >> "$OUT"; continue
  fi
  /bin/sleep 2
  if [ "${WINDOWED:-0}" = 1 ]; then
    clog="$OUT.client.log"; : > "$clog"
    # shellcheck disable=SC2086
    open -W -n build/Remote.app --stdout "$clog" --stderr "$clog" --args --pair "$PAIR" --host "$H" --bitrate 60 $cargs </dev/null
    ccmd=(cat "$clog")
  else
    # shellcheck disable=SC2086
    ccmd=(build/Remote.app/Contents/MacOS/Remote --headless --pair "$PAIR" --host "$H" --bitrate 60 $cargs)
  fi
  "${ccmd[@]}" 2>&1 </dev/null \
    | grep -E "stats \(median|PROBE|metal presenter|error|fail" | grep -v "d0 0fps" | tail -5 \
    | sed -E "s/ \| view[0-9] renderer[^|]*//g; s/^/[$name] /" | cut -c1-600 >> "$OUT"
  ssh -n "$H" "$HOSTQ" | cut -c1-300 | sed "s/^/[$name host] /" >> "$OUT"
  ssh -n "$H" 'grep "trace:" ~/remote-dev/run.log' | python3 scripts/trace-summary.py | sed "s/^/[$name host] /" >> "$OUT"
done <<< "${CASES:-$DEFAULT_CASES}"
echo DONE >> "$OUT"
