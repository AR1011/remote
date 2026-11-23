#!/bin/bash
# End-to-end pairing test on one Mac (docs/PAIRING.md, "What is and isn't tested"): two identities from two state
# directories, the hosting helper in --foreground on a test port, and the real client code paths (--pair-cli, the
# headless session with --pair, --unpair-cli, --pairs). Nothing is registered with launchd or SMAppService, and
# nothing outside the work directory is touched: no Keychain (REMOTE_PAIR_STORE=file), no
# Bonjour advertising (RHOST_BONJOUR=0), no Tailscale CLI (unless E2E_TAILSCALE=1), --synthetic frames (no Screen
# Recording or Accessibility needed).
#
# Usage: scripts/e2e-pairing.sh [--bundle] [WORKDIR]
#   default    swift build, then the debug binaries in .build/debug
#   --bundle   the release binaries in build/Remote.app (run DEV_TOOLS=1 scripts/bundle.sh first: the hooks this
#              test uses, such as RHOST_DEV_PAIRCODE, SIGUSR1 and --pair-cli, are compiled out of normal release builds)
#   WORKDIR    state dirs and logs (default: a new temp dir). E2E_PORT overrides the port (default 7979).
# Exit status: 0 when every case passes, 1 otherwise. One line per check: "ok …" or "FAIL …".
set -u
cd "$(dirname "$0")/.."
MODE=build
if [ "${1:-}" = "--bundle" ]; then MODE=bundle; shift; fi
W=${1:-$(mktemp -d -t remote-e2e)}
PORT=${E2E_PORT:-7979}
[ "$PORT" = 7878 ] && { echo "e2e: refusing port 7878 (the real host port)" >&2; exit 2; }

if [ $MODE = bundle ]; then
  REMOTE="$PWD/build/Remote.app/Contents/MacOS/Remote"
  RHOST="$PWD/build/Remote.app/Contents/Library/LoginItems/Remote Host.app/Contents/MacOS/rhost"
else
  swift build >"$W.build.log" 2>&1 || { tail -20 "$W.build.log"; echo "FAIL swift build"; exit 1; }
  rm -f "$W.build.log"
  REMOTE="$PWD/.build/debug/Remote"
  RHOST="$PWD/.build/debug/rhost"
fi
[ -x "$REMOTE" ] && [ -x "$RHOST" ] || { echo "FAIL missing binaries ($REMOTE, $RHOST)"; exit 1; }
if "$REMOTE" --pair-cli 2>&1 | grep -q "only in debug builds"; then
  echo "FAIL $REMOTE has no test hooks: build it with DEV_TOOLS=1 scripts/bundle.sh"; exit 1
fi

H=$W/host; C=$W/client; C2=$W/client2; C3=$W/client3; L=$W/logs
rm -rf "$H" "$C" "$C2" "$C3" "$L"; mkdir -p "$H" "$C" "$C2" "$C3" "$L"
HSTARTS=0
export REMOTE_PAIR_STORE=file RHOST_BONJOUR=0
[ "${E2E_TAILSCALE:-0}" = 1 ] || export TAILSCALE_CLI=/nonexistent   # no tailnet addresses in P6: same result every run
unset REMOTE_TLS_FS RHOST_OPEN_PAIRING RHOST_PAIR_LIFETIME
# Clipboard sync is on by default: every session and the host use named test pasteboards (REMOTE_PASTEBOARD, a dev
# tools hook), never the general one, so the user's clipboard is neither read nor changed. RHOST_TEST_LOCKED_FILE
# stands in for the lock screen (locked while the file exists), so this Mac's own lock state doesn't matter.
PB_H=remote-e2e-host-$$; PB_C=remote-e2e-client-$$; LOCKED=$W/host-locked
export REMOTE_PASTEBOARD=$PB_C
rm -f "$LOCKED"
FAILS=0; HPID=; CPIDS=()
echo "e2e: $MODE binaries, port $PORT, work dir $W"

ok() { echo "ok   $*"; }
bad() { echo "FAIL $*"; FAILS=$((FAILS + 1)); }
check() { local what=$1; shift; if "$@"; then ok "$what"; else bad "$what"; fi; }
# wait_for SECONDS CMD...: polls CMD every 0.2 s; true if it succeeds in time.
wait_for() { local n=$(( $1 * 5 )); shift; local i; for ((i = 0; i < n; i++)); do "$@" && return 0; /bin/sleep 0.2; done; return 1; }

cleanup() {
  for p in ${CPIDS[@]+"${CPIDS[@]}"}; do kill "$p" 2>/dev/null; done
  [ -n "$HPID" ] && kill "$HPID" 2>/dev/null && wait "$HPID" 2>/dev/null
  "$REMOTE" --pb-release "$PB_H" 2>/dev/null; "$REMOTE" --pb-release "$PB_C" 2>/dev/null
}
trap cleanup EXIT

# The helper, as the dev path runs it (no launchd, so no XPC): RHOST_DEV_PAIRCODE=1 logs each pairing code, and
# SIGUSR1 opens a new pairing window.
start_host() { # extra env assignments...
  HSTARTS=$((HSTARTS + 1)); HLOG=$L/host-$HSTARTS.log; : >"$HLOG"
  env REMOTE_STATE_DIR="$H" RHOST_DEV_PAIRCODE=1 REMOTE_PASTEBOARD="$PB_H" RHOST_TEST_LOCKED_FILE="$LOCKED" "$@" "$RHOST" --foreground --synthetic --port "$PORT" >>"$HLOG" 2>&1 &
  HPID=$!
  wait_for 15 grep -qE "relay: port $PORT|listener rebuilt|listener: ready" "$HLOG" || { bad "host did not start"; tail -20 "$HLOG"; exit 1; }
  # The relay line is logged before the inner listener is ready on some runs; give the listener a moment.
  wait_for 5 grep -q "listener: ready" "$HLOG"
}
stop_host() { kill "$HPID" 2>/dev/null; wait "$HPID" 2>/dev/null; HPID=; }

hcount() { grep -c -- "$1" "$HLOG"; }
# grows PATTERN N0 SECONDS: until the host log has more than N0 lines matching PATTERN.
grows() { wait_for "$3" bash -c "[ \$(grep -c -- '$1' '$HLOG') -gt $2 ]"; }
codes() { hcount "pairing code: "; }
last_code() { grep "pairing code: " "$HLOG" | tail -1 | grep -oE '[0-9]{6}$'; }
# open_pairing: a new window; prints its code.
open_pairing() {
  local n0 r0; n0=$(codes); r0=$(hcount "listener rebuilt (pairing window opened)")
  kill -USR1 "$HPID"
  grows "pairing code: " "$n0" 5 || { bad "no pairing code logged"; return 1; }
  grows "listener rebuilt (pairing window opened)" "$r0" 5
  last_code
}

# The tools log to stderr ("pair store: …"); keep that in a log, not in the results.
remote_c() { env REMOTE_STATE_DIR="$C" "$REMOTE" "$@" 2>>"$L/tools.log"; }
remote_h() { env REMOTE_STATE_DIR="$H" "$REMOTE" "$@" 2>>"$L/tools.log"; }
pair() { env REMOTE_STATE_DIR="${3:-$C}" "$REMOTE" --pair-cli "127.0.0.1:$PORT" --code "$1" >"$L/pair-$2.out" 2>&1; echo $?; }

# session NAME [ENV=… …] -- ARGS…: a headless session in the background; its exit status goes to NAME.exit.
session() {
  local name=$1; shift; local envs=()
  while [ "$1" != "--" ]; do envs+=("$1"); shift; done; shift
  rm -f "$L/$name.exit"
  ( env REMOTE_STATE_DIR="$C" ${envs[@]+"${envs[@]}"} "$REMOTE" --host 127.0.0.1 --port "$PORT" --headless --displays 1 \
      --size 640x360@1 --hz 30 "$@" >"$L/$name.log" 2>&1 </dev/null; echo $? >"$L/$name.exit" ) &
  CPIDS+=($!)
}
frames() { grep -sEq 'stats \(median.*d0 [1-9][0-9]*fps' "$L/$1.log"; }
exited() { [ -s "$L/$1.exit" ]; }
code() { cat "$L/$1.exit" 2>/dev/null || echo running; }
# expect_exit NAME CODE SECONDS
expect_exit() {
  if wait_for "$3" exited "$1" && [ "$(code "$1")" = "$2" ]; then ok "$1 exits $2"
  else bad "$1 exit $(code "$1"), want $2: $(grep 'disconnected:' "$L/$1.log" | tail -1 | cut -c1-160)"; fi
}

json_field() { python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))[sys.argv[2]])' "$1" "$2"; }
# rec STATE PEER FIELD: a field of one pair record, from `Remote --pairs list` ("none" if there is no such record).
rec() {
  env REMOTE_STATE_DIR="$1" "$REMOTE" --pairs list 2>/dev/null | python3 -I -c '
import json, sys
r = [x for x in json.load(sys.stdin) if x.get("peerDeviceID") == sys.argv[1]]
print(json.dumps(r[0].get(sys.argv[2])) if r else "none")' "$2" "$3"
}
nrecs() { env REMOTE_STATE_DIR="$1" "$REMOTE" --pairs list 2>/dev/null | python3 -I -c 'import json,sys; print(len(json.load(sys.stdin)))'; }

remote_h --pairs me >"$L/host-me.json" && remote_c --pairs me >"$L/client-me.json" || { bad "--pairs me"; exit 1; }
HID=$(json_field "$L/host-me.json" deviceID); CID=$(json_field "$L/client-me.json" deviceID)
[ "$HID" != "$CID" ] && ok "two identities: host $HID, client $CID" || { bad "one identity for both"; exit 1; }

start_host
ok "host listening on $PORT (pid $HPID)"

echo "--- 1. pair through --pair-cli with the code from the log"
code1=$(open_pairing)
r=$(pair "$code1" ok)
check "pair-cli exit 0" [ "$r" = 0 ]
check "host record for the client, may control = true" [ "$(rec "$H" "$CID" peerMayControlMe)" = true ]
check "client record for the host, may control = false" [ "$(rec "$C" "$HID" peerMayControlMe)" = false ]
check "same pair key on both sides" cmp -s "$H/keys/$CID" "$C/keys/$HID"
ports=$(rec "$C" "$HID" addresses | python3 -I -c 'import json,sys; print(" ".join(sorted({str(a["port"]) for a in json.load(sys.stdin)})))')
check "client record addresses all on port $PORT ($(rec "$C" "$HID" addresses | tr -d ' \n' | cut -c1-160))" [ "$ports" = "$PORT" ]
check "host shows paired" wait_for 3 grep -q "pairing: paired with" "$HLOG"
KIND=$(rec "$H" "$CID" peerKind)   # both identities are this Mac, so both sides store the same kind
check "pairing stored each side's kind (host $KIND, client $(rec "$C" "$HID" peerKind))" \
  [ "$KIND" != null -a "$KIND" != none -a "$KIND" = "$(rec "$C" "$HID" peerKind)" ]

echo "--- 1b. pairing again with a paired device ID is refused; the pair and the code survive"
remote_h --pairs allow "$CID" off >/dev/null || bad "--pairs allow off"
hkey0=$(shasum -a 256 <"$H/keys/$CID"); ckey0=$(shasum -a 256 <"$C/keys/$HID")
code1r=$(open_pairing)
r=$(pair "$code1r" again-paired)
check "re-pair refused: $(tail -1 "$L/pair-again-paired.out" | cut -c1-100)" [ "$r" != 0 -a -n "$(grep peerHasPairing "$L/pair-again-paired.out")" ]
check "host logged the refusal" wait_for 3 grep -q "pairing: refused .* is already paired" "$HLOG"
check "host key for the client unchanged" [ "$(shasum -a 256 <"$H/keys/$CID")" = "$hkey0" ]
check "client key for the host unchanged" [ "$(shasum -a 256 <"$C/keys/$HID")" = "$ckey0" ]
check "can-control stays off" [ "$(rec "$H" "$CID" peerMayControlMe)" = false ]
check "one record on each side" [ "$(nrecs "$H")/$(nrecs "$C")" = 1/1 ]
r=$(pair "$code1r" after-refusal "$C3")
check "the same code still pairs a new Mac" [ "$r" = 0 ]
C3ID=$(env REMOTE_STATE_DIR="$C3" "$REMOTE" --pairs me 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["deviceID"])')
env REMOTE_STATE_DIR="$H" "$REMOTE" --unpair-cli "$C3ID" >/dev/null 2>&1
rm -rf "$C3"; mkdir -p "$C3"
remote_h --pairs allow "$CID" on >/dev/null || bad "--pairs allow on"

echo "--- 1c. idle connections from another address don't lock out a pairing or a session"
# The holder connects from ::1 (the clients use 127.0.0.1, a different address to the host) and keeps 8 idle TCP
# connections open, replacing each one the host closes. Before the per-address limit, 4 of them locked everyone out.
python3 -I - "$PORT" 12 >"$L/holder.out" 2>&1 <<'PY' &
import socket, sys, time, errno
port, secs = int(sys.argv[1]), float(sys.argv[2])
held, opened, end = [], 0, time.time() + secs
while time.time() < end:
    alive = []
    for s in held:
        try:
            if s.recv(1, socket.MSG_PEEK | socket.MSG_DONTWAIT) == b"": s.close(); continue
        except BlockingIOError: pass
        except OSError: s.close(); continue
        alive.append(s)
    held = alive
    while len(held) < 8:
        try: held.append(socket.create_connection(("::1", port), timeout=1)); opened += 1
        except OSError: break
    time.sleep(0.05)
print("holder: opened", opened)
PY
HOLDER=$!; CPIDS+=($HOLDER)
wait_for 5 grep -q "client connected: \[::1\]\|pre-auth.*\[::1\]" "$HLOG" || /bin/sleep 1
code1c=$(open_pairing)
r=$(pair "$code1c" while-held "$C3")
check "pairing works while another address holds 8 idle connections: $(tail -1 "$L/pair-while-held.out" | cut -c1-100)" [ "$r" = 0 ]
session H1 -- --pair "$HID" --duration 3
wait_for 15 frames H1 && ok "a paired session connects while the holder runs" || bad "H1 no frames while held"
expect_exit H1 0 15
wait "$HOLDER" 2>/dev/null
check "holder ran ($(cat "$L/holder.out"))" grep -q "holder: opened" "$L/holder.out"
check "host closed the holder's extras: $(grep -c "pre-auth: .*\[::1\]\|TLS not finished" "$HLOG") times" grep -q "pre-auth: 2 connections from \[::1\] already waiting\|TLS not finished" "$HLOG"
C3ID=$(env REMOTE_STATE_DIR="$C3" "$REMOTE" --pairs me 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["deviceID"])')
env REMOTE_STATE_DIR="$H" "$REMOTE" --unpair-cli "$C3ID" >/dev/null 2>&1
rm -rf "$C3"; mkdir -p "$C3"

echo "--- 2. connect with the pair key, stream headless, relayed path hint"
# Drop peerKind from both records (as in a pair from before kinds): the session's hello and ack bring it back.
for f in "$H/pairs.json" "$C/pairs.json"; do
  python3 -I -c 'import json,sys; p=sys.argv[1]; d=json.load(open(p)); [r.pop("peerKind", None) for r in d["pairs"]]; json.dump(d, open(p, "w"))' "$f"
done
session S1 -- --pair "$HID" --path tailnetRelayed --duration 6
if wait_for 15 frames S1; then ok "S1 frames: $(grep -m1 'stats (median' "$L/S1.log" | grep -oE 'd0 [0-9]+fps [0-9.]+Mbps')"; else bad "S1 no frames"; fi
expect_exit S1 0 15
check "host admitted a paired peer" grep -q "admitted paired peer" "$HLOG"
if [ "$KIND" != '"unknown"' ]; then
  check "the session refreshed both kinds (host $(rec "$H" "$CID" peerKind), client $(rec "$C" "$HID" peerKind))" \
    [ "$(rec "$H" "$CID" peerKind)" = "$KIND" -a "$(rec "$C" "$HID" peerKind)" = "$KIND" ]
fi
check "session-path line with relayed=true" grep -q 'session-path: .*"relayed":true' "$L/S1.log"
check "host saw pathInfo relayed=true" grep -q "path: wan=false relayed=true" "$HLOG"
check "host admitted it over ECDHE-PSK (the default)" grep -q "admitted paired peer .*TLS suite 0xCCAC" "$HLOG"
session S1fs REMOTE_TLS_FS=0 -- --pair "$HID" --duration 3
expect_exit S1fs 27 15
check "S1fs says forward secrecy is off here" grep -q "disconnected: .*requires forward secrecy" "$L/S1fs.log"
check "host: rejected with forwardSecrecy" grep -q "rejecting .*: forwardSecrecy" "$HLOG"

echo "--- 2b. a second paired Mac gets busy; the same Mac replaces its own session"
code1b=$(open_pairing)
r=$(env REMOTE_STATE_DIR="$C2" "$REMOTE" --pair-cli "127.0.0.1:$PORT" --code "$code1b" >"$L/pair-c2.out" 2>&1; echo $?)
check "second client paired" [ "$r" = 0 ]
session B1 -- --pair "$HID" --duration 40
wait_for 15 frames B1 && ok "B1 (client) frames" || bad "B1 no frames"
session B2 REMOTE_STATE_DIR="$C2" -- --pair "$HID" --duration 5
expect_exit B2 23 15
check "B1 still running after the busy reject" [ ! -s "$L/B1.exit" ]
session B3 -- --pair "$HID" --duration 3
expect_exit B1 0 10
wait_for 15 frames B3 && ok "B3 (same Mac) replaced B1 and streams" || bad "B3 no frames"
expect_exit B3 0 15
env REMOTE_STATE_DIR="$H" "$REMOTE" --unpair-cli "$(env REMOTE_STATE_DIR="$C2" "$REMOTE" --pairs me 2>/dev/null | python3 -I -c 'import json,sys; print(json.load(sys.stdin)["deviceID"])')" >/dev/null 2>&1
check "second client's pairing removed on the host" [ "$(nrecs "$H")" = 1 ]

echo "--- 2c. clipboard: text client to host, PNG host to client, nothing while locked, --no-clipboard, host off"
# pb_is NAME TYPE FILE: the named pasteboard's first item has TYPE with exactly FILE's bytes.
pb_is() { "$REMOTE" --pb-read "$1" "$2" 2>/dev/null | cmp -s - "$3"; }
pbw() { "$REMOTE" --pb-write "$@" 2>>"$L/tools.log"; }
hn() { grep -c -- "$1" "$HLOG"; }
printf 'e2e clipboard text %s' "$RANDOM" >"$L/clip1.txt"; printf 'e2e clipboard text two %s' "$RANDOM" >"$L/clip2.txt"
head -c 600000 /dev/urandom >"$L/clip1.png"; head -c 300 /dev/urandom >"$L/clip2.png"; head -c 300 /dev/urandom >"$L/clip3.png"
pbw "$PB_C" public.utf8-plain-text "$L/clip2.txt"   # on the client before the session: must not be sent
hs0=$(hn "clipboard: sending"); hr0=$(hn "clipboard: received")
session K1 -- --pair "$HID" --duration 20
wait_for 15 frames K1 && ok "K1 frames" || bad "K1 no frames"
both_on() { grep -q "clipboard: sync on (client" "$L/K1.log" && grep -q "clipboard: sync on (host" "$HLOG"; }
check "both sides run clipboard sync" wait_for 3 both_on
/bin/sleep 0.8
check "the clipboard from before the session was not sent" [ "$(hn "clipboard: received")" = "$hr0" ]
pbw "$PB_C" public.utf8-plain-text "$L/clip1.txt"
check "text copied on the client is on the host's pasteboard" wait_for 5 pb_is "$PB_H" public.utf8-plain-text "$L/clip1.txt"
pbw "$PB_H" public.png "$L/clip1.png"
check "a 600 KB PNG copied on the host is on the client's pasteboard, byte for byte" wait_for 10 pb_is "$PB_C" public.png "$L/clip1.png"
check "host sent it in 3 paced chunks" grep -q "clipboard: sending public.png .* in 3 chunks" "$HLOG"
/bin/sleep 1
check "no echo: the host sent once ($(( $(hn "clipboard: sending") - hs0 ))), the client once ($(grep -c "clipboard: sending" "$L/K1.log"))" \
  [ "$(( $(hn "clipboard: sending") - hs0 ))" = 1 -a "$(grep -c "clipboard: sending" "$L/K1.log")" = 1 ]
nl=$(hn "status: locked=true"); nu=$(hn "status: locked=false")
touch "$LOCKED"
grows "status: locked=true" "$nl" 3 || bad "host didn't report locked"
pbw "$PB_H" public.png "$L/clip2.png"
/bin/sleep 1.2
rm -f "$LOCKED"
grows "status: locked=false" "$nu" 3 || bad "host didn't report unlocked"
/bin/sleep 1.2
check "a copy on the locked host was not sent, then or after unlocking" pb_is "$PB_C" public.png "$L/clip1.png"
check "host: a change while locked is not sent" grep -q "clipboard: a change while locked is not sent" "$HLOG"
expect_exit K1 0 25
hs0=$(hn "clipboard: sending"); hr0=$(hn "clipboard: received\|clipboard: ignored")
session K2 -- --pair "$HID" --duration 6 --no-clipboard
wait_for 15 frames K2 && ok "K2 (--no-clipboard) frames" || bad "K2 no frames"
pbw "$PB_C" public.utf8-plain-text "$L/clip2.txt"; pbw "$PB_H" public.png "$L/clip3.png"
/bin/sleep 1.5
check "host: off for the session (the client didn't ask)" grep -q "clipboard: off for this session (the client didn't ask)" "$HLOG"
check "--no-clipboard: no clipboard traffic either way" [ "$(hn "clipboard: sending")" = "$hs0" -a "$(hn "clipboard: received\|clipboard: ignored")" = "$hr0" \
  -a -z "$(grep "clipboard: sync on\|clipboard: received\|clipboard: ignored" "$L/K2.log")" ]
kept() { pb_is "$PB_H" public.png "$L/clip3.png" && pb_is "$PB_C" public.utf8-plain-text "$L/clip2.txt"; }
check "--no-clipboard: both pasteboards kept their own copy" kept
expect_exit K2 0 15
printf '{"shareClipboard":false}' >"$H/settings.json"
session K3 -- --pair "$HID" --duration 3
expect_exit K3 0 15
check "Share clipboard off on the host: the client is told no" grep -q "clipboard: off for this session (the host doesn't share its clipboard)" "$L/K3.log"
check "host: off for the session (Share clipboard is off here)" grep -q "clipboard: off for this session (Share clipboard is off here)" "$HLOG"
rm -f "$H/settings.json"

echo "--- 3. wrong code, then the burned code (from a Mac that isn't paired yet)"
code2=$(open_pairing)
rc0=$(hcount "listener rebuilt (pairing window closed)")
wrong=$(printf '%06d' $(( (10#$code2 + 1) % 1000000 )))
r=$(pair "$wrong" wrong "$C3")
check "wrong code refused: $(tail -1 "$L/pair-wrong.out" | cut -c1-100)" [ "$r" != 0 -a -n "$(grep wrongCode "$L/pair-wrong.out")" ]
check "host logged the wrong code" wait_for 3 grep -q "pairing: wrong code from" "$HLOG"
grows "listener rebuilt (pairing window closed)" "$rc0" 5
r=$(pair "$code2" burned "$C3")
check "burned code refused: $(tail -1 "$L/pair-burned.out" | cut -c1-100)" [ "$r" != 0 -a -n "$(grep notPairing "$L/pair-burned.out")" ]
check "still one record on each side, none on the new Mac" [ "$(nrecs "$H")/$(nrecs "$C")/$(nrecs "$C3")" = 1/1/0 ]

echo "--- 4. can-control off on the host"
session S2 -- --pair "$HID" --duration 40
wait_for 15 frames S2 && ok "S2 frames" || bad "S2 no frames"
t0=$(date +%s)
remote_h --pairs allow "$CID" off >/dev/null || bad "--pairs allow off"
if wait_for 5 exited S2; then ok "S2 closed $(( $(date +%s) - t0 )) s after can-control off (exit $(code S2))"; else bad "S2 still running"; fi
check "host: access revoked" grep -q "closing the session of .*: access revoked" "$HLOG"
session S3 -- --pair "$HID" --duration 5
expect_exit S3 22 15
remote_h --pairs allow "$CID" on >/dev/null || bad "--pairs allow on"
session S4 -- --pair "$HID" --duration 3
wait_for 15 frames S4 && ok "S4 streams again after can-control on" || bad "S4 no frames after can-control on"
expect_exit S4 0 15

echo "--- 5. revoke on the host (Unpair in the host's Settings)"
session S5 -- --pair "$HID" --duration 40
wait_for 15 frames S5 && ok "S5 frames" || bad "S5 no frames"
t0=$(date +%s)
env REMOTE_STATE_DIR="$H" "$REMOTE" --unpair-cli "$CID" >"$L/revoke.out" 2>&1 || bad "host --unpair-cli"
if wait_for 5 exited S5; then ok "S5 closed $(( $(date +%s) - t0 )) s after the revoke (exit $(code S5))"; else bad "S5 still running after the revoke"; fi
check "host record gone" [ "$(rec "$H" "$CID" peerName)" = none ]
check "host key gone" [ ! -e "$H/keys/$CID" ]
session S6 -- --pair "$HID" --duration 5
expect_exit S6 20 15
env REMOTE_STATE_DIR="$C" "$REMOTE" --unpair-cli "$HID" >"$L/client-cleanup.out" 2>&1
check "client cleanup: host not told (it has no record): $(tail -1 "$L/client-cleanup.out")" grep -q "wasn't reached" "$L/client-cleanup.out"
check "client record gone" [ "$(nrecs "$C")" = 0 ]

echo "--- 6. pair again, then unpair from the client"
code3=$(open_pairing)
r=$(pair "$code3" again)
check "pair again exit 0" [ "$r" = 0 ]
n_unpair=$(grep -c "unpair from" "$HLOG")
env REMOTE_STATE_DIR="$C" "$REMOTE" --unpair-cli "$HID" >"$L/unpair.out" 2>&1
check "client unpair reached the host: $(tail -1 "$L/unpair.out")" grep -q "the peer removed us too" "$L/unpair.out"
check "host logged the unpair" [ "$(grep -c "unpair from" "$HLOG")" -gt "$n_unpair" ]
check "host record gone" [ "$(rec "$H" "$CID" peerName)" = none ]
check "client record gone" [ "$(nrecs "$C")" = 0 ]
session S7 -- --pair "$HID" --duration 5
expect_exit S7 20 15

echo "--- 7. a session without --pair refuses to start"
n_conn=$(hcount "admitted\|rejecting")
session N1 -- --duration 5
expect_exit N1 2 10
check "N1 says the Mac must be paired first" grep -q "disconnected: .*must be paired first" "$L/N1.log"
check "the host saw no session attempt" [ "$(hcount "admitted\|rejecting")" = "$n_conn" ]
stop_host

echo "e2e: $FAILS failure(s); logs in $L"
[ "$FAILS" = 0 ]
