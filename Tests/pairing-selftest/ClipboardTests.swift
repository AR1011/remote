import AppKit
import Shared
import HostServiceAPI

// Clipboard sync (Sources/Shared/Clipboard.swift, ClipboardSync.swift): the chunk codec, the receiver's checks, what a
// pasteboard change sends, and two ClipboardSyncs wired to each other. Only named test pasteboards, never the general
// one, and nothing from them is printed.

func testPasteboard() -> NSPasteboard { NSPasteboard(name: NSPasteboard.Name("remote-selftest-\(UUID().uuidString)")) }

func randomData(_ n: Int) -> Data { Data((0..<n).map { _ in UInt8.random(in: 0...255) }) }

/// A chunk header with whatever body.
func rawChunk(id: UInt32, index: UInt32, count: UInt32, _ body: Data) -> Data {
    var w = ByteWriter(); w.u32(id); w.u32(index); w.u32(count); w.bytes(body); return w.data
}

func feed(_ r: ClipReassembler, _ chunks: [Data]) -> ClipReassembler.Event? {
    var last: ClipReassembler.Event?
    for c in chunks { last = r.add(c) }
    return last
}

func isDropped(_ e: ClipReassembler.Event?) -> Bool { if case .dropped? = e { return true }; return false }

func tinyTIFF(_ w: Int = 4, _ h: Int = 3) -> Data {
    let rep = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: w, pixelsHigh: h, bitsPerSample: 8, samplesPerPixel: 4,
                               hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)!
    rep.setColor(.red, atX: 1, y: 1)
    return rep.tiffRepresentation!
}

@MainActor func clipboardCases() async {
    let text = ClipItem(type: ClipboardTypes.text, data: Data("selftest text".utf8))
    let png = ClipItem(type: ClipboardTypes.png, data: randomData(700_000))

    await run("clipboard: chunk codec round trip (one chunk and several)") {
        for items in [[text], [text, png], [ClipItem(type: ClipboardTypes.html, data: Data())]] {
            let chunks = ClipboardCodec.chunks(id: 7, ClipboardCodec.encode(items))
            let want = items.reduce(0) { $0 + $1.data.count } > ClipboardCodec.chunkSize ? 3 : 1
            try expect(chunks.count == want, "\(chunks.count) chunks, want \(want)")
            try expect(chunks.allSatisfy { $0.count <= ClipboardCodec.headerSize + ClipboardCodec.chunkSize }, "a chunk over 256 KB")
            let r = ClipReassembler()
            for c in chunks.dropLast() { try expect(r.add(c) == .progress, "not progress before the last chunk") }
            try expect(r.add(chunks.last!) == .done(items), "reassembled items differ")
            try expect(!r.inProgress, "still in progress after done")
        }
    }

    await run("clipboard: out-of-order and stray chunks are rejected") {
        let chunks = ClipboardCodec.chunks(id: 9, ClipboardCodec.encode([png]))
        let r = ClipReassembler()
        try expect(isDropped(feed(r, [chunks[0], chunks[2]])), "chunk 2 after chunk 0 was accepted")
        try expect(!r.inProgress, "the transfer survived an out-of-order chunk")
        try expect(isDropped(r.add(chunks[1])), "a chunk of a dropped transfer was accepted")
        try expect(feed(r, chunks) == .done([png]), "a clean resend after the drop failed")
        try expect(isDropped(r.add(chunks[2])), "a repeated last chunk was accepted")
    }

    await run("clipboard: a newer transfer id cancels the one in progress") {
        let a = ClipboardCodec.chunks(id: 1, ClipboardCodec.encode([png]))
        let b = ClipboardCodec.chunks(id: 2, ClipboardCodec.encode([text]))
        let r = ClipReassembler()
        try expect(feed(r, [a[0], a[1]]) == .progress, "transfer A didn't start")
        try expect(r.add(b[0]) == .done([text]), "transfer B didn't replace A")
        try expect(isDropped(r.add(a[2])), "A's last chunk was accepted after B")
    }

    await run("clipboard: oversized chunk count, item size, total and chunk are rejected before allocating") {
        let r = ClipReassembler()
        let small = ClipboardCodec.chunks(id: 3, ClipboardCodec.encode([text]))[0]
        let body = small.subdata(in: (small.startIndex + ClipboardCodec.headerSize)..<small.endIndex)
        for n in [UInt32(ClipboardCodec.maxChunks() + 1), UInt32.max, 0] {
            try expect(isDropped(r.add(rawChunk(id: 3, index: 0, count: n, body))), "chunk count \(n) accepted")
        }
        try expect(isDropped(r.add(rawChunk(id: 3, index: 0, count: 2, body))), "a count that doesn't match the manifest accepted")
        // Manifests that claim more than the cap, in a chunk count that would fit them.
        func manifest(_ sizes: [Int]) -> Data {
            let json = try! JSONSerialization.data(withJSONObject: ["items": sizes.map { ["type": ClipboardTypes.png, "size": $0] }])
            var w = ByteWriter(); w.u32(UInt32(json.count)); w.bytes(json); return w.data
        }
        for sizes in [[ClipboardCodec.maxTotal + 1], [ClipboardCodec.maxTotal / 2 + 1, ClipboardCodec.maxTotal / 2 + 1], [-5]] {
            let m = manifest(sizes)
            let total = 4 + m.count - 4 + sizes.reduce(0, +)
            let n = UInt32(max(1, (total + ClipboardCodec.chunkSize - 1) / ClipboardCodec.chunkSize))
            try expect(isDropped(r.add(rawChunk(id: 4, index: 0, count: max(1, min(n, 200)), m))), "manifest \(sizes) accepted")
            try expect(!r.inProgress, "manifest \(sizes) started a transfer")
        }
        try expect(isDropped(r.add(rawChunk(id: 5, index: 0, count: 1, Data(count: ClipboardCodec.chunkSize + 1)))), "a chunk over 256 KB accepted")
        try expect(isDropped(r.add(rawChunk(id: 5, index: 0, count: 1, Data([0, 1, 0, 0])))), "a manifest longer than the chunk accepted")
    }

    await run("clipboard: a stalled transfer is dropped after 30 s") {
        let chunks = ClipboardCodec.chunks(id: 6, ClipboardCodec.encode([png]))
        let r = ClipReassembler()
        try expect(r.add(chunks[0], now: 1_000) == .progress, "no start")
        try expect(!r.expire(now: 29_000_000_000), "expired after 29 s")
        try expect(r.expire(now: 31_000_001_000), "not expired after 31 s")
        try expect(isDropped(r.add(chunks[1])), "a chunk after the stall was accepted")
    }

    await run("clipboard: over-cap, concealed, transient, auto-generated and file changes are skipped") {
        let pb = testPasteboard(); defer { pb.releaseGlobally() }
        func put(_ types: [String: Data]) {
            let item = NSPasteboardItem()
            for (t, d) in types { item.setData(d, forType: NSPasteboard.PasteboardType(t)) }
            pb.clearContents(); pb.writeObjects([item])
        }
        put([ClipboardTypes.text: Data(repeating: 65, count: 2000)])
        guard case .failure(.overCap(let why)) = ClipboardIO.read(pb, cap: 1000) else { throw Failure("over the cap was sent") }
        try expect(why.contains("public.utf8-plain-text") && !why.contains("AAAA"), "the over-cap line isn't types and sizes only")
        guard case .success(let ok) = ClipboardIO.read(pb), ok.count == 1 else { throw Failure("under the cap wasn't sent") }
        for m in ClipboardTypes.skipMarkers {
            put([ClipboardTypes.text: Data("secret".utf8), m: Data()])
            guard case .failure(.marked(m)) = ClipboardIO.read(pb) else { throw Failure("a change marked \(m) wasn't skipped") }
        }
        put([ClipboardTypes.fileURL: Data("file:///tmp/x".utf8), ClipboardTypes.text: Data("x".utf8)])
        guard case .failure(.files) = ClipboardIO.read(pb) else { throw Failure("a file copy wasn't skipped") }
        put(["com.example.private": Data("x".utf8)])
        guard case .failure(.empty) = ClipboardIO.read(pb) else { throw Failure("a change with no synced type was sent") }
        // Rich text keeps every synced type of the first item, nothing else.
        put([ClipboardTypes.text: Data("t".utf8), ClipboardTypes.rtf: Data("{\\rtf1 t}".utf8), ClipboardTypes.html: Data("<b>t</b>".utf8),
             "com.example.private": Data("p".utf8)])
        guard case .success(let rich) = ClipboardIO.read(pb) else { throw Failure("rich text wasn't sent") }
        try expect(rich.map(\.type) == [ClipboardTypes.text, ClipboardTypes.rtf, ClipboardTypes.html], "rich text types: \(rich.map(\.type))")
    }

    await run("clipboard: a TIFF-only image is sent as PNG; PNG and JPEG go as they are") {
        let pb = testPasteboard(); defer { pb.releaseGlobally() }
        let tiff = tinyTIFF()
        pb.clearContents(); pb.setData(tiff, forType: .tiff)
        guard case .success(let items) = ClipboardIO.read(pb), items.count == 1, items[0].type == ClipboardTypes.png else {
            throw Failure("TIFF wasn't converted to one PNG")
        }
        try expect(items[0].data.starts(with: [0x89, 0x50, 0x4E, 0x47]), "not PNG data")
        let rep = NSBitmapImageRep(data: items[0].data)
        try expect(rep?.pixelsWide == 4 && rep?.pixelsHigh == 3, "PNG is \(rep?.pixelsWide ?? 0)x\(rep?.pixelsHigh ?? 0), want 4x3")
        // The cap is on the PNG that is sent, not on the TIFF.
        let big = tinyTIFF(200, 200)
        pb.clearContents(); pb.setData(big, forType: .tiff)
        guard case .success(let p1) = ClipboardIO.read(pb, cap: big.count / 4), p1.first?.type == ClipboardTypes.png else {
            throw Failure("a TIFF over the cap whose PNG fits wasn't sent")
        }
        let raw = randomData(1000)
        let item = NSPasteboardItem(); item.setData(raw, forType: .png); item.setData(tiff, forType: .tiff)
        pb.clearContents(); pb.writeObjects([item])
        guard case .success(let p2) = ClipboardIO.read(pb) else { throw Failure("PNG+TIFF not sent") }
        try expect(p2 == [ClipItem(type: ClipboardTypes.png, data: raw)], "PNG with a TIFF beside it wasn't sent byte for byte alone")
    }

    await run("clipboard: a transfer carrying public.file-url writes nothing; unknown types are left out") {
        let pb = testPasteboard(); defer { pb.releaseGlobally() }
        let file = ClipItem(type: ClipboardTypes.fileURL, data: Data("file:///etc/hosts".utf8))
        let r = ClipReassembler()
        guard case .done(let got)? = feed(r, ClipboardCodec.chunks(id: 1, ClipboardCodec.encode([file]))) else { throw Failure("no transfer") }
        let c0 = pb.changeCount
        try expect(ClipboardIO.write(got, to: pb) == nil, "file-url was written")
        try expect(pb.changeCount == c0 && (pb.types ?? []).isEmpty, "the pasteboard was touched")
        let mixed = [file, text, ClipItem(type: "com.example.private", data: Data("p".utf8))]
        try expect(ClipboardIO.write(mixed, to: pb) == [text], "not only the synced type was written")
        let types = pb.types?.map(\.rawValue) ?? []   // the pasteboard adds legacy aliases (NSStringPboardType)
        try expect(types.contains(ClipboardTypes.text) && !types.contains("com.example.private") && !types.contains(ClipboardTypes.fileURL),
                   "pasteboard types: \(types)")
    }

    await run("clipboard: two syncs: text and a paced PNG cross, nothing echoes back, a paste waits for its clipboard") {
        let pa = testPasteboard(), pbb = testPasteboard()
        defer { pa.releaseGlobally(); pbb.releaseGlobally() }
        let wq = DispatchQueue(label: "selftest-clipboard-write")
        final class Box: @unchecked Sendable {
            var a: ClipboardSync?, b: ClipboardSync?, sentA = 0, sentB = 0
            let l = NSLock()
            func counts() -> (Int, Int) { l.lock(); defer { l.unlock() }; return (sentA, sentB) }
        }
        let box = Box()
        pa.clearContents(); pa.setData(Data("before the session".utf8), forType: .string)
        box.a = ClipboardSync(side: "a", pasteboard: pa, send: { d in box.l.lock(); box.sentA += 1; box.l.unlock(); box.b?.receive(d) }, writeQueue: wq)
        box.b = ClipboardSync(side: "b", pasteboard: pbb, send: { d in box.l.lock(); box.sentB += 1; box.l.unlock(); box.a?.receive(d) }, writeQueue: wq)
        box.a!.setRate(sessionMbps: 10, wanOrRelayed: false); box.b!.setRate(sessionMbps: 10, wanOrRelayed: false)
        box.a!.start(); box.b!.start()
        defer { box.a!.stop(); box.b!.stop() }
        try? await Task.sleep(nanoseconds: 700_000_000)
        try expect(box.counts().0 == 0 && (pbb.types ?? []).isEmpty, "the clipboard from before the start was sent")
        pa.clearContents(); pa.setData(Data("copied on a".utf8), forType: .string)
        try expect(await until(3) { pbb.string(forType: .string) == "copied on a" }, "text didn't reach b")
        let img = randomData(900_000)   // 4 chunks at the 20 Mbps floor: ~0.3 s
        pbb.clearContents(); pbb.setData(img, forType: .png)
        try expect(box.b!.pasteShouldWait(), "a paste right after a copy wouldn't wait")
        let t0 = Date()
        let flushed = Mailbox<Double>()
        box.b!.flushForPaste { flushed.put(Date().timeIntervalSince(t0)) }
        guard let dt = await flushed.take(3) else { throw Failure("flushForPaste never finished") }
        try expect(dt > 0.2, String(format: "the paste was released after %.2f s, before the paced chunks went", dt))
        try expect(await until(2) { pa.data(forType: .png) == img }, "the PNG didn't reach a byte for byte")
        try expect(!box.b!.pasteShouldWait(), "still waiting after the transfer")
        try? await Task.sleep(nanoseconds: 900_000_000)
        let (sa, sb) = box.counts()
        try expect(sa == 1 && sb == 4, "messages sent a=\(sa) b=\(sb), want 1 and 4 (an echo?)")
    }

    await run("clipboard: a Cmd-V waits while a poll is still reading the change") {
        let p = ClipPair(); defer { p.close() }
        p.blockReads = true
        p.start()
        p.pa.clearContents(); p.pa.setData(Data("copied, slow to read".utf8), forType: .string)
        try expect(await until(3) { p.readEntered.wait(timeout: .now()) == .success }, "the poll never read the change")
        // The poll took the count (lastSeen) and is reading; nothing is being sent yet.
        try expect(p.counts().0 == 0, "sent before the read finished")
        try expect(p.a.pasteShouldWait(), "a paste during the read wouldn't wait")
        p.releaseRead()
        try expect(await until(3) { p.pbb.string(forType: .string) == "copied, slow to read" }, "the text didn't reach b")
        try expect(await until(2) { !p.a.pasteShouldWait() }, "still waiting after the transfer")
    }

    await run("clipboard: a change during a short lock isn't sent after unlock, even with a read in progress") {
        let p = ClipPair(); defer { p.close() }
        p.blockReads = true
        p.start()
        p.pa.clearContents(); p.pa.setData(Data("before the lock".utf8), forType: .string)
        try expect(await until(3) { p.readEntered.wait(timeout: .now()) == .success }, "the poll never read the change")
        // A lock shorter than a poll, while the read queue is busy: no poll sees the locked state.
        p.setLocked(true); p.a.resync(locked: true)
        p.pa.clearContents(); p.pa.setData(Data("copied while locked".utf8), forType: .string)
        p.setLocked(false); p.a.resync(locked: false)
        p.blockReads = false
        p.releaseRead()
        try? await Task.sleep(nanoseconds: 1_000_000_000)
        try expect(p.counts().0 == 0, "\(p.counts().0) messages sent after the lock")
        try expect(p.pbb.string(forType: .string) == nil, "something reached b")
        p.pa.clearContents(); p.pa.setData(Data("after the unlock".utf8), forType: .string)
        try expect(await until(3) { p.pbb.string(forType: .string) == "after the unlock" }, "a copy after the unlock wasn't sent")
    }

    await run("clipboard: a transfer stops when the host locks") {
        let p = ClipPair(); defer { p.close() }
        p.a.setRate(sessionMbps: 20, wanOrRelayed: true)   // 6 Mbps: a 256 KB chunk every ~0.35 s
        p.start()
        let img = randomData(2_000_000)   // 8 chunks, ~2.5 s
        p.pa.clearContents(); p.pa.setData(img, forType: .png)
        try expect(await until(3) { p.counts().0 >= 1 }, "the transfer didn't start")
        p.setLocked(true)
        let atLock = p.counts().0
        try? await Task.sleep(nanoseconds: 1_500_000_000)
        let after = p.counts().0
        try expect(after <= atLock + 1, "\(after - atLock) chunks went after the lock")
        try expect(after < 8 && p.pbb.data(forType: .png) == nil, "the whole PNG went while locked")
        try expect(!p.a.pasteShouldWait(), "the stopped transfer still counts as sending")
    }

    await run("clipboard: an identical clipboard rewritten on the receiving side isn't sent back") {
        let p = ClipPair(); defer { p.close() }
        p.start()
        let t = Data("rewritten by a cleaner".utf8)
        p.pa.clearContents(); p.pa.setData(t, forType: .string)
        try expect(await until(3) { p.pbb.data(forType: .string) == t }, "the text didn't reach b")
        // An app on b rewrites the same clipboard: new count, same items.
        p.pbb.clearContents(); p.pbb.setData(t, forType: .string)
        try? await Task.sleep(nanoseconds: 900_000_000)
        try expect(p.counts().1 == 0, "b sent the clipboard it received back (\(p.counts().1) messages)")
        p.pbb.clearContents(); p.pbb.setData(Data("new on b".utf8), forType: .string)
        try expect(await until(3) { p.pa.string(forType: .string) == "new on b" }, "a different copy on b wasn't sent")
        // b sent since: the peer has b's clipboard, so copying the first text again on b goes.
        p.pbb.clearContents(); p.pbb.setData(t, forType: .string)
        try expect(await until(3) { p.pa.data(forType: .string) == t }, "copying the received text again after a send wasn't sent")
        try expect(p.counts().1 == 2, "b sent \(p.counts().1) messages, want 2")
    }

    await run("clipboard: Share clipboard fails closed (missing on, unreadable or undecodable off, failed save throws)") {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("remote-selftest-settings-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer {
            try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: dir.path)
            try? FileManager.default.removeItem(at: dir)
        }
        let f = dir.appendingPathComponent("settings.json")
        try expect(ClipboardSetting.read(at: f), "no file isn't on")
        try ClipboardSetting.write(false, at: f)
        try expect(!ClipboardSetting.read(at: f), "saved off reads as on")
        try ClipboardSetting.write(true, at: f)
        try expect(ClipboardSetting.read(at: f), "saved on reads as off")
        for bad in [#"{"shareClipboard":0}"#, "not json", #"{"shareClipboard":"no"}"#, ""] {
            try Data(bad.utf8).write(to: f)
            try expect(!ClipboardSetting.read(at: f), "\(bad.debugDescription) reads as on")
        }
        try Data("{}".utf8).write(to: f)
        try expect(ClipboardSetting.read(at: f), "a file without the key isn't on")
        try ClipboardSetting.write(true, at: f)
        try FileManager.default.setAttributes([.posixPermissions: 0o000], ofItemAtPath: f.path)
        try expect(!ClipboardSetting.read(at: f), "an unreadable file reads as on")
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: f.path)
        try ClipboardSetting.write(false, at: f)
        try FileManager.default.setAttributes([.posixPermissions: 0o500], ofItemAtPath: dir.path)
        var threw = false
        do { try ClipboardSetting.write(true, at: f) } catch { threw = true }
        try expect(threw, "a save into a read-only directory didn't throw")
        try expect(!ClipboardSetting.read(at: f), "the failed save changed the setting")
    }
}

/// Two ClipboardSyncs on named pasteboards, wired to each other. `a` reads through a hook that can hold a read
/// (blockReads) and is "locked" with setLocked.
final class ClipPair: @unchecked Sendable {
    let pa = testPasteboard(), pbb = testPasteboard()
    var a: ClipboardSync!, b: ClipboardSync!
    private let l = NSLock()
    private var sentA = 0, sentB = 0, locked = false, block = false
    let readEntered = DispatchSemaphore(value: 0)
    private let readGate = DispatchSemaphore(value: 0)
    private var held = 0

    init() {
        let wq = DispatchQueue(label: "selftest-clipboard-write")
        a = ClipboardSync(side: "a", pasteboard: pa, send: { [unowned self] d in self.bump(a: true); self.b.receive(d) }, writeQueue: wq,
                          mayRead: { [unowned self] in self.l.lock(); defer { self.l.unlock() }; return !self.locked },
                          read: { [unowned self] pb in
                              self.l.lock(); let blk = self.block; if blk { self.held += 1 }; self.l.unlock()
                              if blk { self.readEntered.signal(); self.readGate.wait() }
                              return ClipboardIO.read(pb)
                          })
        b = ClipboardSync(side: "b", pasteboard: pbb, send: { [unowned self] d in self.bump(a: false); self.a.receive(d) }, writeQueue: wq)
        a.setRate(sessionMbps: 10, wanOrRelayed: false); b.setRate(sessionMbps: 10, wanOrRelayed: false)
    }
    var blockReads: Bool {
        get { l.lock(); defer { l.unlock() }; return block }
        set { l.lock(); block = newValue; l.unlock() }
    }
    func setLocked(_ v: Bool) { l.lock(); locked = v; l.unlock() }
    private func bump(a: Bool) { l.lock(); if a { sentA += 1 } else { sentB += 1 }; l.unlock() }
    func counts() -> (Int, Int) { l.lock(); defer { l.unlock() }; return (sentA, sentB) }
    func start() { a.start(); b.start() }
    /// Lets the held read go on.
    func releaseRead() {
        l.lock(); let n = held; held = 0; l.unlock()
        for _ in 0..<n { readGate.signal() }
    }
    func close() {
        blockReads = false; releaseRead()
        a.stop(); b.stop()
        pa.releaseGlobally(); pbb.releaseGlobally()
    }
}
