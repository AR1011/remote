# Usage

- [Setup](#setup)
- [Pairing and connecting](#pairing-and-connecting)
- [The launcher](#the-launcher)
- [Menu bar](#menu-bar)
- [Keyboard shortcuts](#keyboard-shortcuts)
- [Clipboard](#clipboard)
- [rhost options](#rhost-options)
- [Session options](#session-options)
- [Environment variables](#environment-variables)
- [Troubleshooting](#troubleshooting)
- [Testing and benchmarks](#testing-and-benchmarks)

The terms in this guide:
- **Host:** the Mac you want to use remotely. It runs the hosting helper, **Remote Host**: `rhost`, nested in
  `Remote.app` at `Contents/Library/LoginItems/Remote Host.app`. launchd starts it while hosting is on.
- **Client:** the Mac you sit at. It runs `Remote.app`, whose executable `Remote` is the launcher and menu bar app, and
  also each session (a child process started with `--host …`).

One `Remote.app` does both: every Mac can connect to others, and it hosts when "Allow this Mac to be controlled" is on.

## Setup

### Build

```sh
scripts/bundle.sh
```

This runs `swift build -c release` and assembles `build/Remote.app`:

| Path in Remote.app | What | Bundle ID |
|---|---|---|
| `Contents/MacOS/Remote` | the UI and the client session | `dev.remote.rclient` |
| `Contents/Library/LoginItems/Remote Host.app` | the hosting helper, `rhost` (no Dock icon, no menu bar item) | `dev.remote.rhost` |
| `Contents/Library/LaunchAgents/dev.remote.host.plist` | the helper's launchd job, registered through SMAppService | |

Both bundles are ad-hoc signed with a designated requirement on their bundle IDs, so the privacy grants in System
Settings survive rebuilds. Set `SIGN_ID="Developer ID Application: …"` to sign with a team identity instead (hardened runtime, the default
designated requirement). The script prints both requirements. You can build on either Mac and copy `Remote.app`.

### Host

1. Copy `Remote.app` to the host (for example to /Applications), open it, and turn on "Allow this Mac to be
   controlled". Remote registers the helper's launchd job (`SMAppService`, label `dev.remote.host`). If macOS asks,
   allow **Remote Host** in System Settings › General › Login Items. The helper keeps running when you quit Remote,
   starts at login, and launchd restarts it within a second if it crashes (a clean exit is not restarted). Its log is
   `~/Library/Logs/Remote Host.log`. Turning the switch off unregisters the job and stops the helper.
   *Not yet tested on a real login:* this SMAppService registration and the Login Items approval. The automated
   tests run the helper in the foreground or as a hand-made launchd job (see [Testing](#testing-and-benchmarks)).
2. When hosting turns on, the helper asks for the two permissions it needs:
   - **Screen Recording.** Without it, capture fails. macOS (seen on macOS 27) files the helper's request under the
     app that contains it, so System Settings lists it as **Remote**, not Remote Host: turn on "Remote". After the
     grant the helper restarts itself. Use `--synthetic` to test the link without this grant.
   - **Accessibility.** rhost needs it to inject mouse and keyboard events and to move windows ("Bring Windows Here").
     This one is listed as **Remote Host**.

   The UI asks for Accessibility only for "Send all shortcuts", so System Settings can list two Accessibility entries,
   "Remote" and "Remote Host".
3. If the macOS firewall is on, allow incoming connections for Remote Host. rhost listens on TCP **7878** on all
   interfaces; use `--port` to change the port.
4. **Dev agent.** `scripts/deploy-host.sh` runs the same helper as the LaunchAgent `dev.remote.rhost` instead, from
   `~/remote-dev/Remote.app`, with your rhost args and the XPC service, so the UI on that Mac
   shows it. While `~/Library/LaunchAgents/dev.remote.rhost.plist` exists, the UI shows hosting as "Managed by the dev
   LaunchAgent" and doesn't register its own job. rhost writes its pid to `$RHOST_PIDFILE` (the dev agent:
   `~/remote-dev/rhost.pid`; otherwise `host.pid` in the state directory).

rhost runs only under launchd (`RHOST_LAUNCHD=1`) or with `--foreground`; opened any other way, it exits. One rhost
runs at a time: a lock at `~/Library/Application Support/Remote/host.lock` keeps the dev agent, the SMAppService job
and foreground runs apart.

rhost keeps its virtual displays after a client disconnects, and recreates them at startup from the last layout
(`~/.rremote-displays.json`). This keeps windows where they were, and it keeps a Mac with its lid closed awake between
sessions. While no client is connected, the kept displays mirror the Mac's real display. So far this has been
verified only with a stand-in display, with the lid closed. Pass `--drop-displays` to remove the displays at the end
of each session instead.

### Client

Open `Remote.app` with no arguments to get the launcher. If you pass any `--` flag, it connects straight away instead
(see [Session options](#session-options)). When **Send all shortcuts** is on, which is the default, Remote asks for
**Accessibility**: it needs that to capture ⌘Tab, Spaces switching and other system shortcuts.

## Pairing and connecting

Two Macs pair once; the protocol and the threat model are in [PAIRING.md](PAIRING.md). Pairing is the only way in: a
Mac that isn't paired can't connect.

1. On the host (hosting on), choose **Pair a New Mac…** in Remote's menu bar panel. It shows a 6-digit code for
   5 minutes. The code works once: the first attempt, right or wrong, uses it up, and a wrong one shows on the host
   as "A wrong code was entered from <address>". Click again for a new code.
2. On the other Mac, find the host and choose **Pair…**, then type the code:
   - **Nearby:** Macs on the same network that have hosting on, found with Bonjour (`_rremote._tcp`). One that is
     showing a code says "Ready to pair". The first time, macOS asks to let Remote find devices on the local network.
   - **Tailscale:** the macOS peers of your tailnet, read from the Tailscale CLI (`tailscale status --json`; the
     app's bundled CLI, Homebrew's, or `$TAILSCALE_CLI` in debug builds). The app's CLI is run only if it is
     signed by Tailscale; another one only if it, and its directory, are owned by root or you and not writable by
     group or others (a group-writable `/opt/homebrew/bin` doesn't qualify). A peer whose traffic goes through a
     DERP relay shows a "Relayed" badge.
   - **Add Mac by Address…:** any hostname or IP, and the port.
3. When it succeeds, both Macs list each other under **Paired Macs**. The host lets the new Mac control it; the Mac
   that typed the code doesn't let the host control it unless you turn that on (on the success screen, or in Settings
   › Paired Macs › "Can control this Mac").

**Connecting.** Click **Both**, **Left** or **Right** on a paired Mac. Remote tries its addresses in order, moving on
when one is unreachable: its Bonjour address if it was seen in the last minute; its tailnet name, then its tailnet IPs,
if Tailscale runs and the peer is online; the last address that worked; the addresses you added; then any other
stored address. The session gets
`--pair <device ID>` and reads the key from the pair store itself. The default bitrate follows the path: 60 Mbps on a
LAN, 30 on a direct tailnet path, 10 (at most 60 Hz) on a relayed or unknown one; a value set for that Mac wins.
During a session on a non-LAN path, the panel shows the round trip, and "Slow path" when it stays above 40 ms for 5 s.

**Icons.** Each Mac shows an icon for its type: MacBook, Mac mini, Mac Studio, iMac or Mac Pro. Remote picks it
by itself. A Mac with a built-in battery is a MacBook; otherwise its model ID decides. Each Mac sends its type while
pairing and at the start of each session, and a hosting Mac also puts it in its Bonjour advert, so Nearby Macs show
it before you pair. Tailscale peers show a plain screen until they are paired. To choose another icon for a paired
Mac, click its icon in Settings › Paired Macs, or use **Icon** in that Mac's settings (the slider icon on its row in
the panel). **Automatic** goes back to the detected type. The choice stays on this Mac.

**Unpairing.** Settings › Paired Macs › Unpair, on either Mac. Remote tells the other Mac (if it can reach it within
5 s) and removes the pairing here either way. On the host, unpairing or turning off "Can control this Mac" ends that
Mac's running session at once.

## The launcher

The left column lists your saved Macs. **Add Mac** pairs a new one: **Pair a New Mac…**, or **Add Mac by Address…**
for a hostname or IP that isn't listed. A saved Mac that isn't paired (for example after Unpair) shows "Not paired"
and a **Pair…** button; it can't connect until you pair it again. For each Mac you can set:

| Setting | Choices | Flag passed to the session |
|---|---|---|
| Use | **Both/All screens**, or **One screen** (click the screen you want in the arrangement) | `--displays 1 --screens N` for one screen |
| Quality (bitrate per display) | Standard 30, High 60 (default), Very high 100, Maximum 150, Wired 300 or Wired 500 Mbps | `--bitrate` |
| Frame rate | Match display (up to 120 Hz), 60 Hz, 30 Hz | `--hz` |
| Codec | HEVC (default), H.264 | `--codec` |
| Cursor | Local, no lag (default); or drawn by the remote (lags by one round trip) | `--remote-cursor` |
| Display | Fastest, Metal (default, no vsync, can tear on fast motion); Metal synced to refresh; System video layer | `--presenter`, `--present-sync` |
| Send all shortcuts to the remote | on (default) | `--capture` |
| Show stats overlay | off (default) | `--stats` |

**Connect** starts the session as a child process with full-screen windows. Its log goes to `~/Library/Logs/rclient.log`.
When a session ends with an error, the launcher shows the reason from that log, for example that the host no longer
knows this Mac.
If you close the launcher window, the app keeps running in the menu bar.

The Wired presets are meant for a wired link. On Wi-Fi, desktop content stays far below 150 Mbps.

## Menu bar

**Client** (the `display.2` icon): the panel shows the running session, with its layout, a timer and a
**Disconnect** button. Below that is each saved Mac, with one button per layout: **Both** (or **All**), **Left**,
**Right**. The button you click applies to that connection only; the Mac's saved layout doesn't change. The slider
icon opens that Mac's settings. The panel also has **Open Remote…** and **Quit Remote**.

**Host:** the helper has no menu bar item of its own. Remote's menu shows this Mac's hosting state, which it gets from
the helper over XPC: which client is connected, from which address, the screens and their resolutions, the codec and
bitrate, and how long the session has lasted. When no client is connected, it shows how many virtual screens are
ready. While a session runs, the card has two buttons:
- **Bring Windows Here** moves windows from the Mac's own screen onto the virtual displays.
- **Disconnect** ends the session.

Hosting can be turned off in any state, "failed" included. Turning it off while a Mac is being controlled asks for
confirmation first, since that ends the session. Only one copy of Remote runs at a time: opening a second one brings
the first one's window forward.

## Keyboard shortcuts

These work on the client during a session.

| Keys | Action |
|---|---|
| ⌃⌥⇧Q | End the session (when the session is frontmost) |
| ⌃⌥⇧S | Show or hide the stats overlay |
| ⌃⌥⌘Esc | Turn key capture off or on (with `--capture`) |

## Clipboard

While a session runs, what you copy on either Mac can be pasted on the other.

- **What syncs:** plain text, rich text (RTF), HTML, URLs, PNG and JPEG images. Every one of these types on the copied
  item goes, so rich text keeps its formatting. An image that is only TIFF is sent as PNG.
- **What doesn't:** files, every item after the first when several are copied, and anything a password manager marks
  as concealed, transient or auto-generated. Those copies are skipped entirely.
- **Size cap:** 32 MB per copy. A bigger copy is skipped, and the log says so (types and sizes only).
- **When:** only copies made after the session started. A locked host doesn't send its clipboard, and copies made
  while it is locked aren't sent later. It still receives one.
- **Paste right after a copy:** ⌘V on the client waits up to 1 s until the copied item has gone to the host.
  Large images are sent in pieces at about 30% of the session's bitrate, so video keeps flowing.
- **Privacy prompt:** on macOS 15.4 and later, macOS may ask on each Mac whether an app may paste from other apps:
  Remote on the Mac you sit at, Remote Host on the Mac you control. On the host the prompt shows on its screens, so
  you see it in the session. Allow it, or choose Always Allow for that app in System Settings, Privacy & Security,
  Paste from Other Apps, so it doesn't ask again. With Deny, that Mac doesn't send its clipboard (the log says so once).
- **Setting:** Settings, This Mac, Share clipboard. It is on by default and covers both roles, so sync runs only when
  both Macs have it on. A change applies to the next session. For a session started by hand, `--no-clipboard` turns it
  off.

Remote never logs clipboard contents, only types and byte counts.

## rhost options

| Flag | Meaning |
|---|---|
| `--foreground` | Run outside launchd (dev and tests). There is no XPC then: the Mach service needs a launchd job. |
| `--open-pairing` | Open a pairing window once listening. With `RHOST_DEV_PAIRCODE=1` and `--foreground`, the code is logged. |
| `--port N` | Listen port. The default is 7878. |
| `--tiles CxR` | Encode each display as C×R tiles (1–8 each), sending only the changed ones. The default is `2x2`; `$RHOST_TILES` sets the same thing. |
| `--no-cursor` | Don't draw the remote cursor into the stream. |
| `--drop-displays` | Remove the virtual displays when the client disconnects. The default keeps them. |
| `--synthetic` | Stream a generated test pattern instead of the screen. Needs no permissions. |
| `--test-window` | Put an animated window on each virtual display, so there is changing content. The `--probe` latency test needs it. |
| `--test-noise` | Like `--test-window`, with full-screen noise: the worst case for the encoder. |
| `--test-textedit` | A test hook that uses TextEdit as the content. |
| `--test-blast` | No encoder: fill the send path with filler to measure the transport alone. |
| `--spike-vd WxH@S` | Create one virtual display, print its details, keep it for 20 s, then exit. |

## Session options

When no `--` flag is given, Remote starts the launcher instead of connecting. A session exits with one of these
codes, which the launcher turns into a sentence: 0 ended normally, 20 the host no longer knows this Mac (pair again),
21 the pair keys don't match, 22 the host doesn't allow this Mac to control it, 23 someone else is using the host,
24 unreachable, 26 version mismatch, 27 the host requires forward secrecy and this Mac runs with `REMOTE_TLS_FS=0`,
2 started without `--host` or `--pair`, 1 other errors. 25 is no longer used. The last `disconnected: …` line in the
log says the same.

| Flag | Meaning |
|---|---|
| `--host H` | Host address. Always pass it: the built-in default is a development address. The launcher passes it for you. |
| `--port N` | Host port. The default is 7878. |
| `--pair ID` | Required: the device ID of the host, which must be paired with this Mac (`Remote --pairs list` shows the IDs). The key comes from the pair store, never from the command line. Without `--pair`, the session doesn't start: it says the Mac must be paired first and exits 2. The launcher passes it for you. |
| `--path KIND` | `lan`, `tailnetDirect`, `tailnetRelayed`, `tailnetUnknown` or `manual`, from the launcher. It picks the default bitrate and tells the host whether the path is relayed. |
| `--displays N` | Number of remote displays. The default is one per local screen (or per screen in `--screens`). |
| `--screens 1,0` | Which local screens to use (NSScreen indexes), in order. |
| `--size WxH@S` | Override the size of each virtual display, in points, and its scale, for example `1920x1080@2`. By default each one matches its local screen. |
| `--hz N` | Refresh rate to request. The default is the local screen's maximum, between 30 and 120. |
| `--codec hevc\|h264` | The default is `hevc`. |
| `--bitrate MBPS` | Bitrate per display. The default depends on the path: 60 on a LAN, 30 on a direct tailnet path, 10 (and at most 60 Hz) on a relayed or other non-LAN path. |
| `--fullscreen` | A borderless window covering each local screen used. Without it, the session opens normal windows. |
| `--capture` | Grab all keys with an event tap (needs Accessibility). |
| `--remote-cursor` | Hide the local cursor and use the one drawn into the video. It lags. |
| `--name NAME` | The Mac's name, shown on the lock screen and in window titles. |
| `--stats` | Start with the stats overlay on. |
| `--presenter metal\|avsb` | How decoded tiles reach the screen. The default is `metal`. |
| `--present-sync 0\|1` | Metal: wait for vsync. The default is 0, which is about 9 ms sooner and can tear. |
| `--drawables 2\|3` | Metal: the `maximumDrawableCount`. The default is 3; 2 measured worse. |
| `--metal-cs none` | Metal: no layer colorspace. The default is sRGB. |
| `--no-clipboard` | No clipboard sync in this session. The launcher passes it when Share clipboard is off. |
| `--headless` | No windows: decode only and print stats. For testing. |
| `--duration S` | Exit after S seconds. |
| `--dump DIR` | Write a PNG of each display's frame at frame `--dump-at N` (the default is 120). |
| `--probe N` | Measure click-to-pixel latency N times. Needs a host started with `--test-window`. |
| `--input-test`, `--cursor-test` | Scripted input and cursor tests used during development. |

On a non-LAN path the session logs `session-path: {"rttMs":…,"relayed":…,"wan":…}` every 2 s (once on a LAN), and
sends the same as `pathInfo` to the host, which sizes its flow-control window by it.

## Environment variables

| Variable | Side | Effect |
|---|---|---|
| `REMOTE_STATE_DIR=path` | both | Move the state directory (`~/Library/Application Support/Remote`: device ID, pairs, keys, `host.lock`, `settings.json` with Share clipboard), for example to run two identities on one Mac. |
| `RHOST_PAIR_LIFETIME=S` | host | Test hook: pairing window lifetime in seconds, 1 to 3600 (default 300). |
| `RHOST_DEV_PAIRCODE=1` | host | Test hook, with `--foreground` only: log each pairing code, and let SIGUSR1 open a new pairing window. |
| `RHOST_OPEN_PAIRING=1` | host | Test hook: open a pairing window once listening (the same as `--open-pairing`). |
| `REMOTE_PAIR_STORE=file\|keychain` | both | Override where pair keys are kept. The default is files for ad-hoc builds and the login keychain for team-signed ones. |
| `REMOTE_TLS_FS=0` | both | Turn off forward secrecy: sessions use plain PSK (0xA8, AES-GCM) instead of ECDHE-PSK (0xCCAC, the default). Set it on both Macs: a host with it on refuses a Mac that offers only 0xA8, and that Mac shows why (exit 27). |
| `TAILSCALE_CLI=path` | both | Test hook: the Tailscale CLI to use. In release builds only a path that isn't executable counts: it turns the CLI off. |
| `RHOST_LOG=path` | host | Append the log to this file (the SMAppService job logs to `~/Library/Logs/Remote Host.log`). |
| `RHOST_BONJOUR=0` | host | Don't advertise on Bonjour. |
| `REMOTE_PASTEBOARD=name` | both | Test hook: clipboard sync uses the named pasteboard `name` instead of the general one, so two processes on one Mac don't share it. `Remote --pb-write NAME TYPE FILE`, `--pb-read NAME TYPE` and `--pb-release NAME` set, read and release a named pasteboard. |
| `RHOST_TEST_LOCKED_FILE=path` | host | Test hook: the host counts as locked while this file exists. |

| `RHOST_TILES=CxR` | host | Tile grid (the same as `--tiles`). |
| `RHOST_RELAY=0` | host | Listen with the NWListener directly instead of the relay socket. This caps the host at about 110 Mbps; see ARCHITECTURE. |
| `RHOST_PIDFILE=path` | host | Pidfile location (default: `host.pid` in the state directory). |
| `RHOST_TRACE=1` | host | Log a per-probe timeline (`trace:` lines) and the ScreenCaptureKit lag. |
| `RHOST_EXPFPS=N` | host | Override the encoder's ExpectedFrameRate (0 = unset). |
| `RHOST_REALTIME=0` | host | Drop the encoder's RealTime hint. |
| `RHOST_LLRC=1` | host | Try low-latency rate control. It measured slower at 4K on an M2 Pro. |
| `RHOST_SPEED=1`, `RHOST_REFS=N`, `RHOST_MAXDELAY=N` | host | Encoder experiments: prioritize speed, the reference buffer count, the max frame delay. |
| `RHOST_SCK_FPS=N`, `RHOST_SCK_QDEPTH=N` | host | ScreenCaptureKit max frame rate (0 = no limit) and queue depth (the default is 5). |
| `RHOST_TILE_ASYNC=1` | host | Send tiles independently instead of in whole groups. This can show seams. |
| `RHOST_DIRTY_DEBUG=N`, `RHOST_CURSOR_DEBUG=1` | host | Debug logging. |
| `RHOST_SYNTH_BGRA=1` | host | `--synthetic` produces BGRA instead of YUV. |
| `RHOST_MIRROR_PROBE=1` | host | A test hook for idle mirroring; it reads commands from `~/remote-dev/probe-cmd`. |
| `RCLIENT_PRESENTER`, `RCLIENT_PRESENT_SYNC`, `RCLIENT_DRAWABLES` | client | Defaults for `--presenter`, `--present-sync`, `--drawables`. |
| `RCLIENT_PREVIEW_LOCK=typing\|checking\|failed` | client | Preview the lock-screen overlay. |
| `RCLIENT_PREVIEW_PANEL[=connected]` | client | Debug builds only: open the menu bar panel at launch. |
| `REMOTE_FAKE_SERVICES=1` | client | Debug builds only: run the UI on made-up data (no helper, pair store or network). `REMOTE_FAKE_PAIRING=ok\|wrong\|expire\|none` scripts its fake pairing window. |

"Test hook": only in builds with `REMOTE_DEV_TOOLS`, which debug builds have; for a release bundle with them, run
`DEV_TOOLS=1 scripts/bundle.sh` (for `scripts/e2e-pairing.sh --bundle`), and never ship it. Release builds ignore
them. `--open-pairing`, `Remote --pair-cli`, `Remote --pairs allow` and `Remote --pb-…` are test hooks too.

The launcher passes its own environment on to the sessions it starts, so you can set one of these for a launcher run:

```sh
open -n --env RCLIENT_PRESENT_SYNC=1 build/Remote.app
```

## Troubleshooting

- **The client can't connect, or the connection times out.**
  - Check that hosting is on: Remote's menu shows "Waiting · N screens ready" under This Mac. On the command line,
    `Remote.app/Contents/MacOS/Remote --host-service status` asks the helper directly.
  - Run `lsof -nP -iTCP:7878 -sTCP:LISTEN` on the host to see what holds the port.
  - Allow Remote Host in the host's firewall, and check that both Macs are on the same network.
  - The first connection after the host's lid closes can wait about 25 s for TCP; the client keeps retrying.
- **Pairing fails.**
  - "… isn't showing a code": no pairing window is open on the host, or its code was already used (each code works
    once). Choose Pair a New Mac… on the host again.
  - "That code isn't right, and it no longer works": get a new code.
  - "… is pairing with another Mac": another Mac is pairing with it right now.
  - "… is already paired with this Mac": pairing never replaces a pairing. Unpair this Mac on the other one (Settings ›
    Paired Macs), then pair again. "… already paired with a Mac that has the same ID": unpair that one here first.
- **A paired Mac can't connect.** The session's exit code says why: "no longer knows this Mac" (20) means the host
  removed the pairing, so unpair here and pair again; "doesn't allow this Mac to control it" (22) means "Can control
  this Mac" is off for this Mac on the host; "busy" (23) means another paired Mac has a session.
- **"cannot listen on 7878", or "Not listening on port 7878" in the menu.** Another rhost, or an old process, holds
  the port. rhost retries the bind for 45 s, then falls back to listening directly. If that fails too, a helper run by
  launchd stays up and tries again every 30 s (so the menu can still show the state and turn hosting off); with
  `--foreground` it exits.
- **"… must be paired first".** Only paired Macs can connect. Pair the two Macs (see
  [Pairing and connecting](#pairing-and-connecting)). A session started by hand needs `--pair` with the host's device
  ID, from `Remote --pairs list`.
- **Black screens.** There are two usual causes:
  - The helper lacks Screen Recording. Turn on **Remote** in System Settings › Privacy & Security › Screen & System
    Audio Recording; the helper restarts itself.
  - The host is locked. While the host is locked, macOS shows only the lock backdrop, and Remote shows its lock
    overlay on top. Type the password and press Return.
- **The mouse and keyboard do nothing.** Either Remote Host lacks Accessibility, or, for system shortcuts, Remote lacks
  Accessibility. After you grant it, restart the app.
- **The lid is closed.** Keep rhost running: its virtual displays count as external displays, so the Mac stays awake
  in clamshell mode, and it can be unlocked from the client. If rhost isn't running when you close the lid, the Mac
  sleeps and you can't reach it.
- **Windows are on the wrong screen** after you connect: use **Bring Windows Here** in Remote's menu on the host.
- **Latency spikes.** Look at Network in the stats overlay (⌃⌥⇧S). On Wi-Fi, p95 spikes of 60–160 ms are common;
  wired Ethernet on the host removes most of them.

## Testing and benchmarks

**Headless client.** It decodes without any windows and prints per-display stats every second: fps, Mbps, and the
median/p95 of encode, network, decode and total time.

```sh
build/Remote.app/Contents/MacOS/Remote --pair HOST_ID --host HOST --headless --displays 2 --size 1920x1080@2 --hz 120 --duration 12
# input-to-pixel latency (host started with --test-window):
build/Remote.app/Contents/MacOS/Remote --pair HOST_ID --host HOST --headless --displays 1 --size 1920x1080@2 --hz 120 --probe 100
```

`HOST_ID` is the host's device ID, from `Remote --pairs list`. The two Macs must be paired first.

**The helper's IPC from the command line.** `Remote --host-service CMD` talks to the helper on this Mac over XPC.
Run the bundled binary: the helper accepts only code signed as `dev.remote.rclient`.

| CMD | Effect |
|---|---|
| `status` | One status snapshot, as JSON. |
| `watch [S]` | Every snapshot the helper pushes, for S seconds (default 10). |
| `disconnect`, `bring-windows` | The host card's two buttons. |
| `open-pairing`, `close-pairing` | Open a pairing window (prints its code in builds with the test hooks; release builds print it blank, as in `status` and `watch`) or close it. |
| `request screenRecording\|accessibility` | Ask for a permission (the helper shows the system prompt). |
| `state`, `enable`, `disable` | The UI's view of hosting; register or unregister the SMAppService job. |

Pairing from the command line (the same code paths as the UI; each takes `REMOTE_STATE_DIR`):

| Command | Effect |
|---|---|
| `Remote --pair-cli HOST[:PORT] --code 123456` | Test hook: pair with a Mac that shows this code; prints the new record. It refuses a Mac whose device ID is already paired (on either side): unpair first. |
| `Remote --unpair-cli PEER_ID` | Unpair: tell the peer (5 s), then remove the pairing here. |
| `Remote --pairs list` / `me` | This Mac's pair records (no keys) / its device identity, as JSON. |
| `Remote --pairs allow PEER_ID on\|off` | Test hook: the "Can control this Mac" switch of one pairing. |

**Tests.**
- `swift run pairing-selftest`: the pairing protocol and session authentication, in-process over loopback (29 cases).
- `swift run discovery-selftest`: the Bonjour TXT codec and a Bonjour round trip, the Paired/Nearby/Tailscale merge,
  and the Tailscale CLI parsing. It advertises a test service on a port other than 7878.
- `scripts/e2e-pairing.sh [--bundle]`: two identities on one Mac (two state directories), a helper in `--foreground`
  on port 7979 with `--synthetic`, and the real client paths: pair with the code from the helper's log, stream
  headless with `--pair`, a re-pair that is refused, 8 idle connections from ::1 that don't lock out pairing or a
  session, a wrong then a used code, "Can control" off, revoke on the host, unpair from the client, and a session
  without `--pair`, which refuses to start. `--bundle` runs it against `build/Remote.app`, built with `DEV_TOOLS=1 scripts/bundle.sh`. It
  exits non-zero on any failure and registers nothing with launchd.

**On one Mac, by hand.** Run a second helper with its own port and state directory, in the foreground (no XPC), pair
a second identity with it, then connect. This needs the test hooks (`DEV_TOOLS=1 scripts/bundle.sh`):

```sh
R=build/Remote.app/Contents/MacOS/Remote
REMOTE_STATE_DIR=/tmp/rr-host RHOST_DEV_PAIRCODE=1 \
  "build/Remote.app/Contents/Library/LoginItems/Remote Host.app/Contents/MacOS/rhost" --foreground --synthetic --port 7979 --open-pairing &
REMOTE_STATE_DIR=/tmp/rr-client $R --pair-cli 127.0.0.1:7979 --code CODE   # CODE: the "pairing code:" line of the helper
REMOTE_STATE_DIR=/tmp/rr-client $R --pair "$(REMOTE_STATE_DIR=/tmp/rr-host $R --pairs me | python3 -c 'import json,sys; print(json.load(sys.stdin)["deviceID"])')" \
  --host 127.0.0.1 --port 7979 --headless --duration 5
```

For the XPC as well, run it as a launchd job: write a plist with `LABEL=dev.remote.rhost.test APP=$PWD/build/Remote.app
DEVDIR=/tmp/rr-dev scripts/host-plist.py /tmp/rr.plist $HOME --synthetic --port 7979`, then
`launchctl bootstrap gui/$(id -u) /tmp/rr.plist`, and `launchctl bootout gui/$(id -u)/dev.remote.rhost.test` when done.

**Dev scripts.** These assume SSH access to the host. Set `RHOST` to the host's SSH address, or put the address in
`~/.rremote-host`.

| Script | What it does |
|---|---|
| `scripts/deploy-host.sh [rhost args]` | Rsyncs `Remote.app` to `~/remote-dev/` on the host and (re)starts its nested rhost as the LaunchAgent `dev.remote.rhost` (plist from `scripts/host-plist.py`), which restarts it after a crash. Host environment goes in `RHOST_ENV="K=V K2=V2"`. If the new helper doesn't log both permissions within 20 s, the script says so and exits 5. |
| `scripts/stop-host.sh` | Stops the deployed rhost (boots out the LaunchAgent, so it is not restarted). |
| `scripts/client.sh [args]` | Starts Remote through LaunchServices, so permission prompts name Remote: no args for the UI, or session flags (`--pair HOST_ID --host HOST …`). The log goes to `~/Library/Logs/rclient.log`. |
| `scripts/bench.sh OUT` | For each case, redeploys rhost with a test window, runs the headless client as a paired session and appends the client and host stats to `OUT`. |

`bench.sh` reads these variables:
- `CASES="name|host args|client args"`, one case per line.
- `PROBES=N`, the probe count.
- `RHOST_ENV="RHOST_TRACE=1"`, which also adds the host-side probe timeline medians (`scripts/trace-summary.py`).
- `WINDOWED=1`, which runs the client in windows instead of headless. Always cap windowed cases with `--duration`.

The script passes `--host` and `--pair` to the client itself. The pair ID is `RPAIR` if set; otherwise the device ID
of the pair record (from `Remote --pairs list`) whose addresses include the host address, or of the only record. If
it finds no single record, it stops before deploying. It leaves the
host running with `--test-window`; afterwards, redeploy without it. Runs of 40 s show effects such as encoder clock
changes that the default 12 s cases miss.

**Screenshots.** Run `scripts/render-screenshots/render.sh` to render `docs/images/` offline from the SwiftUI views with
fake data.
