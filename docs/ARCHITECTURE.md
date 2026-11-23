# Architecture

Unless a section says otherwise, the numbers below come from one test setup:
- **Host:** an M2 Pro MacBook Pro on Wi-Fi.
- **Client:** an M5 with two 4K 120 Hz monitors.
- **Load:** animated test windows on 3840×2160 virtual displays in a 120 Hz mode.

"Total" means capture to decoded frame on the client. The host and client clocks are aligned with pings.

## Pipeline

```mermaid
flowchart LR
  subgraph host [rhost]
    VD[Virtual displays<br>CGVirtualDisplay SPI] --> SCK[ScreenCaptureKit<br>frames + dirty rects]
    SCK --> T[TiledEncoder<br>2x2, changed tiles only]
    T --> VT[VideoToolbox HEVC<br>one session per tile]
    VT --> TLS[TLS-PSK NWListener<br>127.0.0.1]
    TLS --> R[Relay<br>BSD socket :7878]
    INJ[CGEvent injection<br>lock-state poll]
  end
  subgraph client [rclient]
    C[NWConnection<br>TLS-PSK] --> A[TileAssembler<br>whole groups]
    A --> D[VideoToolbox decode]
    D --> M[Metal presenter<br>CAMetalLayer]
    K[Mouse + key tap] --> C
  end
  R <--> C
  C -. input, acks, pings .-> INJ
```

1. **Displays.** For each local screen it uses, the client asks for one display with that screen's size in points,
   its scale and its refresh rate (up to 120 Hz). rhost creates matching virtual displays through the private
   `CGVirtualDisplay` interfaces (`Sources/CVirtualDisplay`). To macOS they are real external displays.
2. **Capture.** ScreenCaptureKit captures each display at its refresh rate with a queue depth of 5, and reports dirty
   rectangles with each frame.
3. **Encode.** Each display is split into 2×2 tiles, and each tile has its own HEVC compression session. Only tiles
   that changed are encoded and sent. A display starts a new group only after its previous group has finished
   encoding, so all the changed tiles of one capture travel together.
4. **Flow control.** The host keeps track of video bytes the client hasn't acknowledged. It stops sending past a
   limit: 250 KB, or 1/20 s of the bitrate if that is more. Latency then stays near one round trip plus one frame,
   instead of growing in hidden socket buffers. A tile
   that changed while it was held back keeps its dirty flag and is sent later from the held frame.
5. **Transport.** All traffic uses one TCP connection, which the client opens, wrapped in TLS 1.2 PSK with
   the pair's key (only paired Macs can connect; [PAIRING.md](PAIRING.md)). The messages
   are length-prefixed: hello and ack, video tiles, input, acks, pings, cursor images, lock status, and clipboard
   chunks.
6. **Decode and present.** The client decodes each tile with VideoToolbox, assembles a whole group, and draws it into
   a `CAMetalLayer` without vsync.
7. **Input.** The client sends mouse events in display coordinates and keys as key codes. With `--capture`, an event
   tap grabs system shortcuts. rhost injects everything with `CGEvent`.
8. **Lock screen.** rhost checks every 0.5 s whether the session is locked and sends the state to the client.
   ScreenCaptureKit captures only the lock backdrop, not the password field, so the client draws its own overlay.
   Typed keys still reach the real password field.

## Design decisions

### Clipboard

Both sides run the same `ClipboardSync` (`Sources/Shared/ClipboardSync.swift`), and only when `Hello.clipboard` and
`HelloAck.clipboard` are both true (each Mac's Share clipboard setting; the client's `--no-clipboard`).

- **Wire.** Message `clipboard` (25), both ways. Each message is one chunk: u32 transfer id, u32 chunk index, u32 chunk
  count, then up to 256 KB. The reassembled transfer is a u32 JSON length, the JSON
  `{"items": [{"type": UTI, "size": bytes}]}`, then the item bytes back to back. Chunk 0 must hold the whole JSON.
  A new transfer id cancels the one in progress. The receiver checks the chunk count, each size and the total
  against the 32 MB cap before it reserves memory, wants the chunks in order, drops a transfer that gets no chunk for
  30 s, and writes only the synced types (`Sources/Shared/Clipboard.swift`).
- **Detection.** There is no pasteboard notification, so a timer checks `changeCount` every 300 ms and reads the
  pasteboard only when it moved. The count at the session start is the baseline. After writing a received clipboard
  the side records the count `clearContents()` returned, so it never sends it back. It also keeps a digest of the
  clipboard it received and doesn't send an identical one back, so an app that rewrites the clipboard on both Macs
  can't bounce it forever.
- **Reads off the stream.** Reading the general pasteboard can show the "Paste from other apps" alert on macOS 15.4+
  and block until it is answered. So reads run on a serial queue of their own, never on the video or network queues.
  With `accessBehavior == .alwaysDeny` a side doesn't read at all.
- **Pacing.** A transfer of one chunk goes at once. Longer ones send a chunk, then wait as long as that chunk takes at
  30% of the session's video bitrate (the per-display bitrate times the displays), at least 20 Mbps on a LAN. On a
  WAN or relayed path (`pathInfo`) there is no floor, and the host also uses none until the first `pathInfo`. Chunks
  never go more than 3 s apart, whatever the rate.
- **Paste ordering.** The host writes a received clipboard on the main queue, the queue its input is injected on, so
  it is on the pasteboard before input that arrived after it. A ⌘V on the client right after a copy (the count moved,
  or a transfer is still going) is held, with all input after it, until the last chunk is handed to the connection,
  for at most 1 s.
- **Lock.** The host doesn't read or send its clipboard while it is locked (or its session state is unknown), and the
  copies made then are dropped: on each lock and unlock the current count becomes the baseline, and a transfer in
  progress stops.

### Tiles (2×2, only the changed ones)

Each encoded frame has a fixed cost of about 10 ms, whatever its size: 1080p took 11.5 ms and 4K took 14 ms. Encoder
throughput, on the other hand, is bound by pixels. So encoding only the tiles that changed reduces the engine's
load, but it doesn't shorten the time to encode one frame.

Two busy 4K displays (the median and p95 are total time):

| Grid | fps per display | Total, median / p95 |
|---|---|---|
| Before tiles | 35 | 29 / 96 ms |
| 1×1 | 37–41 | 36–45 / 105–113 ms |
| **2×2, whole groups (default)** | **47** | **26–31 / 94–104 ms** |
| 4×2, whole groups | 47 | 25–31 / 92–104 ms |

In short, tiles improved throughput: 35 to 47 fps per display with both busy, and better results in the all-dirty
noise test. Median latency stayed about the same. 4×2 tiles gained nothing over 2×2. When every tile changes in every
frame, 2×2 costs a little: a synthetic test ran at 50 fps with 2×2 against 60 fps with 1×1.

### Encoder settings

- **One frame in flight per session.** With two frames pending, the second one only waited behind the first. Allowing
  one pending frame cut encode time from 52 to 24 ms.
- **ExpectedFrameRate = fps × tiles × displays.** VideoToolbox sets the media engine's clock from
  ExpectedFrameRate. With 120 declared per tile session, the engine was in fact running 4 tiles × N displays back to
  back, so after 10–20 s it stepped its clock down: per-tile encode time rose from 8 to 24 ms and the frame rate fell
  from 64 to 24 fps. Declaring the real total held 8 ms flat. With two displays the rate stays at 47 fps instead of
  falling to 37, and the probe median improved from 78–80 ms to 51–55 ms.
- **HEVC rather than H.264**, because H.264 was slower on this media engine (26 against 35 fps). Low-latency rate
  control, `PrioritizeEncodingSpeedOverQuality` and `ReferenceBufferCount` were all no better or slower. They remain
  available as environment switches.

### The relay (host send path)

The worst-case content topped out at about 110 Mbps however high the bitrate was set. The cause was the way the
connection was accepted. A connection accepted by `NWListener` is a flow with no file descriptor, and its kernel send
buffer stays at 128 KB. At a 5–10 ms Wi-Fi round trip, that caps the rate at about 105–110 Mbps. Sockets accepted
with `accept()`, and connections the host dials, autotune up to 4 MB. The netbench results, host to client over the
same Wi-Fi:

| Sender | Mbps |
|---|---|
| `NWListener`-accepted `NWConnection`, plain or TLS, with any options | about 110 |
| BSD `accept()` socket | 760–860 |
| BSD accept on :7878 spliced to an `NWListener` on 127.0.0.1 | 755–863 |

The fix is `Sources/rhost/Relay.swift`. A plain dual-stack BSD socket owns the public port. Two copy threads splice
each accepted client to the TLS-PSK `NWListener`, which now listens on loopback only. TLS, the protocol and the
client are unchanged, and the client still opens the only connection. The send buffer size is never set, because
setting it turns autotuning off. The measured effect:
- Host send rate in `--test-blast`: 61–75 Mbps before, 534–688 Mbps after.
- Two noise displays at 300 Mbps: 2–4 fps before, 18–31 fps after. Network time fell from 230–780 ms to 13–26 ms.
- Normal desktop cases didn't change, since they stay well below the old cap.

An earlier attempt had the host dial a data channel back to the client. It was just as fast, but it needed the client
to listen, it failed across NAT and VPN, and it needed Local Network permission. It was reverted.

### Metal presenter (no vsync)

The client first used `AVSampleBufferDisplayLayer`. The Metal presenter decodes into `CVMetalTexture`s and draws all
the tiles of a group into one drawable. The time from decode to glass is the drawable's `presentedTime`.

| Presenter | Decode to glass, median (p95) |
|---|---|
| Metal, vsync, 3 drawables | 12–15 ms (16–21) |
| Metal, vsync, 2 drawables | 13–16 ms (23–27), worse |
| **Metal, `displaySyncEnabled = false` (default)** | **3.7–4.0 ms (4.4–7.4)** |

Turning vsync off saves about 9–10 ms from input to photon. In a real full-screen session on two 4K screens, decode to
on screen measured about 3.5 ms with no dropped frames and no visible problems. The cost is possible tearing on fast
motion. That is why the launcher offers "Metal, synced to refresh" and the system video layer as alternatives. The
stats overlay, the colorspace setting, and full screen against windowed made no measurable difference.

### Display pool (keep the virtual displays)

At first rhost removed its virtual displays at the end of each session, which caused two problems:
- Windows moved around on every connect and disconnect.
- With the lid closed and no virtual display present, the Mac went into clamshell sleep. A new connection then woke
  it only into DarkWake, with the display off and no lock-screen UI, so typing a password couldn't unlock it.

`DisplayPool` (`Sources/rhost/VirtualDisplay.swift`) now keeps the displays between sessions and recreates them at
startup from `~/.rremote-displays.json`. The virtual displays count as external displays, so a Mac with its lid closed
stays awake in clamshell mode. On connect and on input, rhost declares user activity, which forces a full wake. This
was verified with the lid closed: on connect the displays were reused, the user typed the password, and the session
unlocked 6.5 s later, with capture at full rate at once.

While no client is connected, the kept displays mirror the Mac's real display, so windows stay reachable on the Mac
itself. At the start of a session they are un-mirrored; this takes about 0.3 s, and macOS restores the window layout
from before the mirroring. This has been verified only with a virtual stand-in for the real display, with the lid
closed. Real monitors, and opening and closing the lid, are still untested.

### Where the remaining latency goes

The click-to-decoded probe has a median of about 46–55 ms. The host-side trace medians:

| Step | Time |
|---|---|
| Receiving the click and injecting it | 0.1 ms |
| The event reaching the app's `mouseDown` | 7–8 ms |
| The app's change appearing in the first ScreenCaptureKit frame | 12–14 ms |
| Waiting for the tile group | 6–7 ms |
| Encoding | about 6.5 ms |

The network median is about 2 ms, but the p95 on Wi-Fi is 60–160 ms. That tail is the largest gap left; wired
Ethernet removes most of it. The next lever for throughput is the encoder: two 4K displays share one media engine on
the M2 Pro.
