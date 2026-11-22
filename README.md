# Remote

Use your other Mac from this one, on your own monitors, with as little lag as the network allows.

<p align="center">
  <picture>
    <source media="(prefers-color-scheme: dark)" srcset="docs/images/hero-dark.png">
    <img src="docs/images/hero-light.png" width="900" alt="Remote's menu bar panel with paired and nearby Macs, a 6-digit pairing code, and the stats overlay">
  </picture>
</p>

Remote is one app that you install on both Macs. The Mac you want to use creates virtual displays, captures them with
ScreenCaptureKit, encodes the changed parts as HEVC and streams them over an encrypted TCP link. The Mac you sit at
shows each remote display full screen on one of its monitors and sends your mouse and keyboard back.

The remote Mac can have its lid closed and can be locked. You type its password through Remote.

## Highlights

The numbers come from one setup: an M2 Pro MacBook Pro host on Wi-Fi, and an M5 MacBook Air client with two 4K 120 Hz
monitors. The load was an animated test window on each 3840x2160 virtual display. Treat them as one setup's results.

- One busy 4K display runs at about 60 fps, with a median of 15 to 21 ms from capture to decoded frame.
- Two busy 4K displays run at about 47 fps each. Both share the M2 Pro's single media engine, and that engine is the
  limit.
- From a click on the client to the decoded frame that shows the reaction takes 51 to 55 ms at the median. About
  20 ms of that is the remote app redrawing and WindowServer compositing.
- The Metal presenter puts a decoded frame on the glass in about 4 ms, against 12 to 15 ms when it waits for vsync.
- Only changed regions are sent. Each display is split into 2x2 tiles, and the host encodes and sends only the tiles
  that changed.
- You pair two Macs once with a 6-digit code. After that, each session uses a per-pair key with forward secrecy, and
  either Mac can revoke the other.
- One menu bar panel lists your paired Macs, Macs nearby (Bonjour) and Macs on your tailnet (Tailscale). You can also
  add any address by hand.
- Each Mac shows as a MacBook, Mac mini, Mac Studio, iMac or Mac Pro. Remote detects the type and shares it when you
  pair, and you can pick another icon per Mac.

## Requirements

- Two Macs with Apple Silicon. Intel Macs are untested.
- macOS 14 or later is the build target. Remote has been tested on macOS 26 and 27.
- Both Macs on the same network, or on the same tailnet. Wired Ethernet on the host removes most of the latency
  spikes that Wi-Fi adds.
- A Swift 6 toolchain to build it. The Xcode Command Line Tools are enough.

## Quick start

1. Build the app and copy it to /Applications on both Macs.

   ```sh
   scripts/bundle.sh       # -> build/Remote.app, ad-hoc signed
   ```

2. On the Mac you want to use, open Remote and turn on **Allow this Mac to be controlled** in its menu bar panel.
   Grant the two permissions it asks for:
   - Screen Recording, to capture the screens. System Settings lists it as **Remote**.
   - Accessibility, to send input and move windows. System Settings lists it as **Remote Host**.

   Hosting keeps running in the background after you quit Remote and after a restart. It listens on TCP port 7878.

3. On that Mac, choose **Pair a New Mac...** to show a 6-digit code. On the other Mac, find it under **Nearby** or
   **Tailscale** (or use **Add Mac by Address...**), choose **Pair...** and type the code.

4. Connect from the panel. Each paired Mac has **Both**, **Left** and **Right**, for which of your monitors to use.

5. Press **Ctrl-Option-Shift-Q** to end a session, and **Ctrl-Option-Shift-S** to show the stats overlay.

To control the other way round too, turn on hosting on the second Mac and turn on "Can control this Mac" for the
pairing. To revoke a Mac, unpair it in Settings, Paired Macs, on either side.

[docs/USAGE.md](docs/USAGE.md) covers every option, the command line, and troubleshooting.

## Screenshots

| Typing the code | Paired | Paired Macs |
|---|---|---|
| <img src="docs/images/pair-client-entry-dark.png" width="260" alt="Typing the pairing code"> | <img src="docs/images/pair-host-paired-dark.png" width="260" alt="The host after pairing"> | <img src="docs/images/settings-paired-dark.png" width="280" alt="Settings, Paired Macs"> |

| Choosing an icon | A relayed tailnet session | Remote lock screen |
|---|---|---|
| <img src="docs/images/icon-picker-dark.png" width="200" alt="Choosing the icon for a paired Mac"> | <img src="docs/images/panel-relayed-dark.png" width="220" alt="The panel during a relayed session"> | <img src="docs/images/lock-screen-dark.png" width="280" alt="Typing the remote Mac's password"> |

The screenshots are rendered from the real SwiftUI views with made-up names, addresses and stats. Light versions are
in `docs/images/`, and `scripts/render-screenshots/render.sh` regenerates them.

## How it works

```
 host Mac (Remote Host)                                      client Mac (Remote)
 +------------------------------------------+               +---------------------------------------+
 | virtual displays (CGVirtualDisplay)      |               | one full-screen window per display    |
 |   -> ScreenCaptureKit, dirty rects       |   TLS 1.2 PSK |   <- Metal presenter, no vsync wait   |
 |   -> 2x2 tiles, changed ones only        |  -----------> |   <- VideoToolbox HEVC decode         |
 |   -> VideoToolbox HEVC encode            |    TCP 7878   |   <- tile assembler                   |
 |   -> relay socket                        | <-----------  | mouse, keys, acks, pings              |
 | input injection, lock detection          |               | lock-screen and stats overlays        |
 +------------------------------------------+               +---------------------------------------+
```

The client always opens the connection, and nothing listens on the client.
[docs/ARCHITECTURE.md](docs/ARCHITECTURE.md) explains the pipeline and the measurements behind each choice.

## Security

The full threat model is in [docs/PAIRING.md](docs/PAIRING.md).

- Pairing is the only way in: only paired Macs can connect.
- Pairing uses SRP with a one-time 6-digit code. Each code allows one online guess, so an attacker has a one in a
  million chance per pairing window, and the host shows the failed attempt.
- Sessions run over TLS 1.2 with a pre-shared key derived from the pair key, using ECDHE-PSK for forward secrecy. A
  key that leaks later doesn't decrypt recorded sessions.
- A paired Mac with "Can control this Mac" has full control of the host. It sees the screens, types and clicks as
  you, and can type into the lock screen.
- Pair keys are files in `~/Library/Application Support/Remote/keys/` with mode 0600 in ad-hoc signed builds. A
  team-signed build keeps them in the login keychain instead.
- The host listens on all interfaces. It is meant for a trusted LAN or a tailnet, so don't forward port 7878 to the
  internet.

To report a vulnerability, see [SECURITY.md](SECURITY.md).

## Limitations

- Virtual displays use private CoreGraphics interfaces. A macOS update can break them, and the app can't ship on the
  Mac App Store. The bundles are ad-hoc signed.
- There is no audio and no clipboard sync, and only one client can connect at a time.
- Two busy 4K displays are limited by the host's media engine (about 47 fps each on an M2 Pro). Wi-Fi adds latency
  spikes of 60 to 160 ms at the 95th percentile.
- The remote lock screen's password field isn't captured. Remote draws its own field and shows a dot per character.
- Not tested yet: hosting registered as a login item on a real login (testing used a LaunchAgent), the keychain
  backend, and two real Macs over Tailscale. Pairing and sessions between two real Macs over Bonjour work.

## License

MIT. See [LICENSE](LICENSE). Contributions are welcome, see [CONTRIBUTING.md](CONTRIBUTING.md).
