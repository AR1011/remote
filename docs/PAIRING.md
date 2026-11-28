# Pairing: protocol and threat model

Two Macs pair once, by typing a 6-digit code that one of them shows. After that, each session is authenticated by
a key only those two Macs hold. Pairing is the only way in: a Mac that isn't paired can't start a session. This
describes the protocol as it is implemented in `Sources/Pairing`.

## Terms

- **Host (H):** the Mac that shows the code and will be controlled. Its helper, Remote Host, runs the listener.
- **Client (C):** the Mac that types the code.
- **Device ID:** a random UUID per Mac, in `device.json` in the state directory
  (`~/Library/Application Support/Remote`, or `$REMOTE_STATE_DIR`).

## Pairing

**Transport.** Pairing uses the same port as sessions (7878). While a pairing window is open, the host's TLS
listener also accepts a pairing PSK: identity `rr1-pair`, key `SHA256("rremote pairing transport v1")`. That key is
public. It only gets an attacker to the first message, and the host requires the ECDHE-PSK suite 0xCCAC on pairing
connections, so a passive observer can't read the exchange. Outside a window the identity isn't offered and a
pairing attempt fails with TLS error -9864 ("that Mac isn't showing a code").

**Exchange.** SRP-6a (3072-bit group, SHA-512; `adam-fowler/swift-srp` 2.4.1, as in HomeKit Pair-Setup). The SRP
username is `"rremote-pair-v1|" + clientID + "|" + hostID`, so both device IDs are bound into the proof.

| Step | | Content |
|---|---|---|
| P1 | C→H | client ID |
| P2 | H→C | host ID, salt, B; or `notPairing` / `busy` / `version` / `alreadyPaired` |
| P3 | C→H | A, M1. **The host burns the code on receipt, right or wrong.** |
| P4 | H→C | M2 (mutual key confirmation), or `wrongCode` and close |
| P5 | C→H | sealed {name, model, kind} |
| P6 | H→C | sealed {name, model, port, addresses, kind}: its `.local` name and its tailnet name and IPs |
| P7 | C→H | sealed "commit"; the host stores its record |
| P8 | H→C | sealed "ok"; the client stores its record |

Boxes are ChaCha20-Poly1305 under `Kenc = HKDF(K, "rremote-pair-v1-enc", th4)`, with the transcript hash as AAD. The
stored key is `pairKey = HKDF-SHA256(K, salt "rremote-pair-v1-key", info th6 ‖ clientID ‖ hostID)`, so it depends on
the whole authenticated transcript.

**The code and the window.**
- 6 digits from `SecRandomCopyBytes`, uniform. Trivial codes such as 000000 and 123456 are rejected.
- One window per click on "Pair a new Mac". It closes after 5 minutes, at the first P3, on success, or when the user
  closes it. One exchange at a time: a second P1 gets `busy`. P3 must follow P2 within 8 s, and the whole exchange
  must finish within 30 s of P1. A P1 that goes no further is shown on the host with its address.
- So an online guess costs a click on the host and succeeds with probability 10⁻⁶. The host shows "A wrong code was
  entered from <address>".
- The code is never logged, except by a helper started with `--foreground` and `RHOST_DEV_PAIRCODE=1` (tests), and
  only in builds with the test hooks (`REMOTE_DEV_TOOLS`: debug builds, or `DEV_TOOLS=1 scripts/bundle.sh`). Release
  builds of `Remote --host-service` print pairing windows without the code.
- **Cancel aborts.** Cancel on the client's pairing screen, closing its window, or the screen's 30 s limit closes
  the connection at once; nothing is stored after that. (If the user cancels after the host committed at P7, the
  host has a record and the client hasn't: unpair it on the host, then pair again.)

**Pairing never replaces a pair.** A device ID is public (it is in Bonjour TXT), so a pairing that claims a device ID
which already has a record is refused, on either side, before P3, so the code isn't used:
- the host answers a P1 from a paired client ID with `alreadyPaired`. The client shows "<host> is already paired with
  this Mac. To pair again, on <host> unpair this Mac in Settings › Paired Macs";
- the client refuses a P2 whose host ID it already has a record for, and names that pair: "This Mac is already
  paired with a Mac that has the same ID, “<name>” … unpair “<name>” first".
The stores also commit with an insert-only write, which checks for the record under the store's lock, so an existing
pair's key, addresses and "can control" switch are never overwritten. To pair two Macs again, unpair on both sides
first (session exit 21, "the pairing is broken", says so). A one-sided record (a revoke on the host, or a client
unpair that didn't reach the host) only needs unpairing on the side that still has it.

**Defaults after pairing.** The host's record allows the client to control it (`peerMayControlMe = true`), and the
client's record does not allow the host. Either user can change their own side under Settings › Paired Macs.

## Sessions

1. **TLS 1.2 PSK.** The identity is `"rr1:" + clientID` and the PSK is
   `HKDF-SHA256(pairKey, "rremote-tls-psk-v1", "C>H" ‖ clientID ‖ hostID)`, so each direction of a pair has its own
   key. The host's listener holds one PSK per pair record, and it is rebuilt on the same loopback port whenever the
   set changes (pair, unpair, a window opening or closing). Permission toggles don't rebuild it.
2. **Hello proof.** The first message is a `hello` with `deviceID` and
   `proof = HMAC-SHA256(tlsPSK, "rremote-hello-v1" ‖ clientID ‖ hostID ‖ exporter)`, where `exporter` is the TLS
   exporter `EXPORTER-rremote-hello-v1` of this connection. The host recomputes the proof in constant time. This
   is how it knows which pair it is talking to, and a proof can't be replayed on another connection. A hello without
   a device ID and proof gets `helloReject(badProof)`. The client itself refuses to start a session without `--pair`.
3. **Permission.** If the record has "can control" off, the host replies `helloReject(notAllowed)`.
4. **Admission.** Only an authenticated hello touches the running session, and the record and its permission are read
   again at that moment (a revoke may have landed since the proof was checked). The same peer replaces its own
   session (reconnects). A different peer gets `busy`.
   The hello's optional `clientKind` and the ack's `hostKind` carry each Mac's type (the `kind` of P5 and P6, and the
   TXT `k`). Each side stores it in the record as `peerKind` when it is known and differs, so pairs made before
   kinds learn it. A value a build doesn't know decodes as `unknown`.
   The hello's optional `clipboard` says the client wants clipboard sync, and the ack's `clipboard` says the host
   agrees (its Share clipboard is on). Only when both are true do the two sides exchange `clipboard` messages (type
   25, [ARCHITECTURE.md](ARCHITECTURE.md#clipboard)); each side ignores them otherwise. Absent means false, so older
   peers never get them, and the protocol version stays 4.
5. **Revocation.** When a record goes, its permission turns off, or its key changes, the helper closes that peer's
   live session (the pair store posts `dev.remote.pairs-changed`). New connections then fail TLS with -9864, or get
   `notAllowed`.

**Unpair.** Unpairing sends an authenticated `unpair` (device ID and proof, as in a hello) to the peer's known
addresses, with a 5 s budget. The peer removes its record and replies `unpairAck`. The local record and key are
removed either way.

**Before authentication** the host allows at most 2 pending connections per client address and 16 in all. Past either
limit it closes the oldest pending connection, of that address or of the address holding the most, so idle
connections from one address can't lock out a pairing or a reconnect from another. Each connection must finish TLS
within 4 s and send a valid first message within 10 s of being accepted, and its frames are capped at 64 KB.

**A Bonjour advert can claim any device ID.** It can't get a session (only the real Mac has the pair key), but it
could send the client to a wrong address first. So a paired session that gets "unpaired" or "bad key" from an
address other than the last one that worked tries the next address, and with several adverts for one ID the client
prefers the one at an address the record already has.

**Session exit codes.** 20: the host doesn't know this Mac (-9864). 21: the keys don't match. 22: not allowed.
23: busy. 24: unreachable. 26: version mismatch. 27: the host requires forward secrecy and the client runs with
`REMOTE_TLS_FS=0`. 2: started without `--pair` (the Mac must be paired first). 25 is no longer used.

## Storage

- **Records** (non-secret: names, addresses, permissions) are in `pairs.json` in the state directory, mode 0600.
- **Keys:** in an ad-hoc signed build (the default `scripts/bundle.sh`), each 32-byte key is a file
  `keys/<peerDeviceID>`, mode 0600 in a 0700 directory. In a team-signed build they go in the login keychain
  (service `dev.remote.pair`, not synchronised). `REMOTE_PAIR_STORE=file|keychain` overrides the choice.
  Each item's access list trusts both Remote and Remote Host (by their designated requirements), so neither gets a
  keychain prompt for a key the other stored; an item from 1.0.1 or earlier gets that list the first time it is
  read. A key file left by an ad-hoc build moves into the keychain when its pair is first used, and a new pairing
  or an unpair removes any leftover file for that peer.
- **Settings** the UI and the helper share (Share clipboard) are in `settings.json` in the state directory. Without the file Share clipboard is on. A file that can't be read or decoded turns it off.

## Threat model

| Attacker | Gets | Because |
|---|---|---|
| Passive, on the LAN or tailnet | Bonjour TXT (name, device ID, model), traffic sizes and timing | Pairing runs over ECDHE-PSK and SRP resists offline guessing; sessions need the pair key |
| Active MITM during pairing | One guess at 10⁻⁶, visible on the host; the code is then gone | SRP; relaying faithfully never yields K |
| Active MITM later | Nothing; no suite downgrade | PSK auth; the host checks the negotiated suite |
| Paired peer with "can control" off | TLS, then `notAllowed`; it can still unpair itself | The permission is checked after the proof |
| Paired peer posing as another paired peer | Nothing | The proof is keyed by the claimed pair's key and bound to the connection |
| Paired peer with "can control" on | Full control, by design; it can't kick out another peer's session (`busy`) | Policy |
| Paired peer with "can control" on, with Share clipboard on both Macs | The host's clipboard while the host is unlocked, as it already sees the screens; never files or items marked concealed; it can put up to 32 MB of text or images on the host's clipboard | Clipboard sync; the host sends nothing while locked; the receiver checks sizes before allocating and writes only the synced types |
| Revoked peer | Nothing; its live session closes within about a second | The store's change notification |
| Unauthenticated peer on the LAN or tailnet | Which device IDs are paired with a host (TLS -9820 vs -9864 for `rr1:<id>`), and whether a window is open (also TXT `pr`) | TLS-PSK identity lookup; accepted, not fixed |
| Any Mac whose code the user types, claiming a paired Mac's device ID | Nothing; the pairing is refused before P3 | Pairing never replaces a pair |
| Idle TCP connections from one address | Its own 2 pre-auth slots | Per-address limits with eviction; a TLS deadline of 4 s |
| Malware running as the same user | Everything | Out of scope; the Keychain backend at least avoids a plain file. Release builds don't print codes or have the test hooks, but the helper's XPC check is only `identifier "dev.remote.rclient"` on ad-hoc builds |

**Forward secrecy by default.** Sessions use ECDHE-PSK, `TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256` (0xCCAC), and the
host refuses a paired session that negotiated anything else. A pair key stolen later doesn't decrypt recorded
sessions. With `REMOTE_TLS_FS=0` on both sides, sessions use `TLS_PSK_WITH_AES_128_GCM_SHA256` (0xA8) instead, and
then a stolen pair key does decrypt recorded sessions, including lock-screen passwords typed in them. A client whose
setting differs from the host's is told so once its proof checked out (`helloReject` `forwardSecrecy`, session exit 27). Pairing always uses 0xCCAC. The Wired 500 bench
(2026-11-22) measured the cost: about 8–10% of throughput on full-screen noise, nothing measurable on desktop content
or click-to-photon latency.

## What is and isn't tested

- `swift run pairing-selftest`: the exchange, wrong and burned codes, expiry, busy, impersonation, proof replay,
  revocation, forward secrecy, a hello without a device ID, refusing to replace a pair on either side, and Cancel and the
  time limit aborting an exchange, in-process over loopback. It also tests the clipboard chunk codec and the
  receiver's checks (order, cancel, stall, oversized counts and sizes, file URLs), what a copy sends (cap, concealed
  and file copies, TIFF to PNG), and two syncs wired to each other, on named test pasteboards.
- `scripts/e2e-pairing.sh` (and `--bundle`, after `DEV_TOOLS=1 scripts/bundle.sh`): two identities on one Mac, the
  helper in `--foreground` on port 7979, and the real CLI and session code paths, including a re-pair that is
  refused and 8 idle connections from another address (::1) that don't lock out pairing or a session. Its clipboard
  case uses a named pasteboard per side (`REMOTE_PASTEBOARD`): text from the client and a 600 KB PNG from the host
  arrive byte for byte, a locked host sends nothing, and `--no-clipboard` or Share clipboard off on the host means
  no clipboard traffic.
- **Not tested yet:** the Keychain backend (it needs a team-signed build); SMAppService registration on a real
  login; pairing and sessions between two real Macs, over Bonjour, a tailnet or a relayed path; the UI's pairing
  sheets against a live helper (the helper's XPC `open-pairing` was only tested against a fake); clipboard sync on the
  general pasteboard, with the real "Paste from other apps" prompt.
