import AppKit

// Clipboard sync, the pasteboard part (docs/ARCHITECTURE.md, "Clipboard"). Both the host helper and the client
// session run one ClipboardSync per session, only when both sides agreed in the hello (Hello.clipboard and
// HelloAck.clipboard). There is no pasteboard notification, so it polls changeCount every 300 ms and reads the
// contents only when the count changed. Reads happen on a serial queue of their own: on macOS 15.4+ reading the
// general pasteboard can show the "Paste from other apps" alert and block until it is answered, and that must not
// stall the video or the network queue. Clipboard contents are never logged, only types and byte counts.

public enum ClipboardPasteboard {
    /// REMOTE_PASTEBOARD=<name> (dev tools only): use a named pasteboard instead of the general one, so two
    /// processes on one Mac (scripts/e2e-pairing.sh) don't share it and the user's own clipboard is left alone.
    public static var testName: String? {
        #if REMOTE_DEV_TOOLS
        if let n = ProcessInfo.processInfo.environment["REMOTE_PASTEBOARD"], !n.isEmpty { return n }
        #endif
        return nil
    }

    /// The pasteboard the sync reads and writes.
    public static func shared() -> NSPasteboard {
        testName.map { NSPasteboard(name: NSPasteboard.Name($0)) } ?? .general
    }
}

public enum ClipboardIO {
    /// The synced types of the pasteboard's first item (ClipboardCodec.select).
    public static func read(_ pb: NSPasteboard, cap: Int = ClipboardCodec.maxTotal) -> Result<[ClipItem], ClipSkip> {
        guard let item = pb.pasteboardItems?.first else { return .failure(.empty) }
        let types = item.types.map(\.rawValue)
        let markers = (pb.types ?? []).map(\.rawValue)
        return ClipboardCodec.select(types: types, markers: markers, cap: cap) { item.data(forType: NSPasteboard.PasteboardType($0)) }
    }

    /// Writes the synced types among `items` as one pasteboard item. With none of them, leaves the pasteboard alone and
    /// returns nil; else the types written.
    @discardableResult
    public static func write(_ items: [ClipItem], to pb: NSPasteboard) -> [ClipItem]? { writeCounted(items, to: pb).written }

    /// write, and the changeCount clearContents() returned (nil when the pasteboard was left alone).
    public static func writeCounted(_ items: [ClipItem], to pb: NSPasteboard) -> (written: [ClipItem]?, count: Int?) {
        var seen = Set<String>()
        let ok = items.filter { ClipboardTypes.synced.contains($0.type) && seen.insert($0.type).inserted }
        guard !ok.isEmpty else { return (nil, nil) }
        let item = NSPasteboardItem()
        for i in ok { item.setData(i.data, forType: NSPasteboard.PasteboardType(i.type)) }
        let count = pb.clearContents()
        return (pb.writeObjects([item]) ? ok : nil, count)
    }
}

public final class ClipboardSync: @unchecked Sendable {
    /// "host" or "client", for log lines.
    private let side: String
    private let pb: NSPasteboard
    private let isGeneral: Bool
    /// Sends one `clipboard` message on the session's connection.
    private let send: (Data) -> Void
    /// Where received clipboards are written. The host passes main, the queue its input is injected on, so a
    /// clipboard is on the pasteboard before any input that arrived after it.
    private let writeQueue: DispatchQueue
    /// False while changes must not be read or sent (the host while it is locked). Changes seen then are dropped, and
    /// a transfer in progress stops.
    private let mayRead: () -> Bool
    /// Reads the pasteboard (ClipboardIO.read; selftests pass their own to hold a read).
    private let readItems: (NSPasteboard) -> Result<[ClipItem], ClipSkip>

    private let readQueue = DispatchQueue(label: "clipboard", qos: .userInitiated)
    private let sendQueue = DispatchQueue(label: "clipboard-send", qos: .userInitiated)
    private let lock = NSLock()
    // lock:
    private var running = false
    /// The changeCount last dealt with: read (sent or skipped), or written by us. Only a different count is read.
    private var lastSeen = 0
    /// A poll took a change and hasn't started its transfer or skipped it yet (pasteShouldWait is true meanwhile).
    private var pending = false
    /// A received clipboard is being written; polls skip until it is done and lastSeen has its count.
    private var writing = false
    /// Bumped by resync(): a read begun before it is dropped.
    private var epoch = 0
    /// Transfers started and not yet finished or replaced.
    private var sending = 0
    private var rateBytesPerSec = 20_000_000.0 / 8
    private var nextID = UInt32.random(in: 1...0xFFFF)
    private let rx = ClipReassembler()
    private var timer: DispatchSourceTimer?
    /// ClipboardCodec.digest of the clipboard last received and written, until this side sends one: an identical
    /// clipboard is not sent back (an app that rewrites the clipboard on both Macs would bounce it forever).
    private var receivedDigest: Data?
    private var deniedLogged = false, strayLogged = false
    /// Dropped transfers are logged once per transfer id, and at most `maxDropLines` per session.
    private var lastDropLogged: UInt32?, dropLines = 0
    private static let maxDropLines = 20
    // readQueue:
    private var lockedLogged = false
    // sendQueue:
    private var active: (id: UInt32, chunks: [Data], next: Int, waiters: [() -> Void])?
    private var pacer: DispatchWorkItem?

    public init(side: String, pasteboard: NSPasteboard = ClipboardPasteboard.shared(), send: @escaping (Data) -> Void,
                writeQueue: DispatchQueue = .main, mayRead: @escaping () -> Bool = { true },
                read: @escaping (NSPasteboard) -> Result<[ClipItem], ClipSkip> = { ClipboardIO.read($0) }) {
        self.side = side; pb = pasteboard; isGeneral = pasteboard.name == .general
        self.send = send; self.writeQueue = writeQueue; self.mayRead = mayRead; readItems = read
    }

    /// Starts polling and accepting clipboards. What is on the pasteboard now is not sent; only later changes are.
    public func start() {
        lock.lock()
        guard !running else { lock.unlock(); return }
        running = true
        lastSeen = pb.changeCount
        lock.unlock()
        let t = DispatchSource.makeTimerSource(queue: readQueue)
        t.schedule(deadline: .now() + .milliseconds(300), repeating: .milliseconds(300), leeway: .milliseconds(50))
        t.setEventHandler { [weak self] in self?.tick() }
        t.resume()
        lock.lock(); timer = t; lock.unlock()
        log("clipboard: sync on (\(side)\(ClipboardPasteboard.testName.map { ", pasteboard \($0)" } ?? ""))")
    }

    public func stop() {
        lock.lock(); running = false; let t = timer; timer = nil; lock.unlock()
        t?.cancel()
        sendQueue.async { self.finishActive() }
    }

    /// Any queue. The host calls it when it locks or unlocks: what is on the pasteboard now becomes the baseline (so a
    /// copy made during a lock is never sent, even one no poll saw), a read in progress is dropped, and on locking a
    /// transfer in progress stops (on unlocking too, as it may carry a copy made during the lock).
    public func resync(locked: Bool) {
        lock.lock()
        guard running else { lock.unlock(); return }
        lastSeen = pb.changeCount
        epoch &+= 1
        lock.unlock()
        // On unlock too: a transfer running then may carry a copy made during the lock that no poll saw.
        sendQueue.async { self.cancelActive(locked ? "the screen locked" : "the screen unlocked") }
    }

    /// Pacing: 30% of the session's video bitrate (all displays), at least 20 Mbps except on a WAN or relayed path.
    /// Whatever the rate, chunks go at most 3 s apart (pump), well inside the receiver's 30 s stall limit.
    public func setRate(sessionMbps: Int, wanOrRelayed: Bool) {
        let mbps = Double(max(1, sessionMbps)) * 0.3
        lock.lock(); rateBytesPerSec = (wanOrRelayed ? mbps : max(mbps, 20)) * 1_000_000 / 8; lock.unlock()
    }

    // MARK: Receiving

    /// One `clipboard` message from the peer, on the connection's queue.
    public func receive(_ chunk: Data) {
        lock.lock()
        guard running else {
            let first = !strayLogged; strayLogged = true; lock.unlock()
            if first { log("clipboard: ignored a clipboard message (sync not running)") }
            return
        }
        let ev = rx.add(chunk)
        var lines: [String] = []
        if let old = rx.replaced, let l = dropLine(old, "a newer transfer replaced it") { lines.append(l) }
        if case .dropped(let id, let why) = ev, let l = dropLine(id, why) { lines.append(l) }
        lock.unlock()
        lines.forEach { log($0) }
        guard case .done(let items) = ev else { return }
        writeQueue.async { [self] in
            // The write runs outside the lock, so pasteShouldWait and the poll never wait on the pasteboard server.
            lock.lock()
            guard running, !writing else { lock.unlock(); return }
            writing = true
            lock.unlock()
            let (written, count) = ClipboardIO.writeCounted(items, to: pb)
            let digest = written.map { ClipboardCodec.digest($0) }
            lock.lock()
            writing = false
            if let count { lastSeen = count }   // writeObjects doesn't move the count; a later change is another app's
            if let digest { receivedDigest = digest }
            lock.unlock()
            // Peer-supplied type strings are never logged: only allowlisted ones, or a count.
            if let w = written { log("clipboard: received \(clipSummary(w))") }
            else { log("clipboard: received nothing to write (\(items.count) item\(items.count == 1 ? "" : "s") of unsynced types)") }
        }
    }

    /// Lock held. The log line for a dropped transfer: once per transfer id, at most maxDropLines a session.
    private func dropLine(_ id: UInt32, _ why: String) -> String? {
        guard id != lastDropLogged, dropLines <= Self.maxDropLines else { return nil }
        lastDropLogged = id; dropLines += 1
        return dropLines > Self.maxDropLines ? "clipboard: further dropped transfers are not logged"
            : "clipboard: dropped a transfer: \(why)"
    }

    // MARK: Sending

    /// readQueue, every 300 ms.
    private func tick() {
        lock.lock()
        let id = rx.currentID
        let expired = running && rx.expire()
        let line = expired ? dropLine(id, "no chunk for 30 s") : nil
        lock.unlock()
        if let line { log(line) }
        poll()
    }

    /// readQueue. Reads and sends the pasteboard if its changeCount moved since lastSeen.
    private func poll() {
        lock.lock()
        guard running, !writing else { lock.unlock(); return }
        let c = pb.changeCount
        guard c != lastSeen else { lock.unlock(); return }
        lastSeen = c; pending = true
        let ep = epoch
        lock.unlock()
        func skip(_ line: String? = nil) {
            lock.lock(); pending = false; lock.unlock()
            if let line { log(line) }
        }
        guard mayRead() else {
            if !lockedLogged { lockedLogged = true; skip("clipboard: a change while locked is not sent") } else { skip() }
            return
        }
        lockedLogged = false
        if isGeneral, #available(macOS 15.4, *), pb.accessBehavior == .alwaysDeny {
            lock.lock(); let first = !deniedLogged; deniedLogged = true; lock.unlock()
            skip(first ? "clipboard: not sending: Paste from Other Apps is set to Deny for this app in System Settings" : nil)
            return
        }
        let r = readItems(pb)
        // Locked meanwhile, resynced, or changed again while reading (a newer copy, or a clipboard we wrote): drop
        // this read. A newer copy is the next poll's.
        let stillMay = mayRead()
        let digest: Data?
        if case .success(let items) = r { digest = ClipboardCodec.digest(items) } else { digest = nil }
        lock.lock()
        guard stillMay, running, !writing, epoch == ep, pb.changeCount == c else { pending = false; lock.unlock(); return }
        guard case .success(let items) = r else {
            pending = false; lock.unlock()
            switch r {
            case .failure(.empty), .success: break
            case .failure(let why): log("clipboard: not sent: \(why)")
            }
            return
        }
        if let d = digest, d == receivedDigest {
            pending = false; lock.unlock()
            log("clipboard: not sent: the same as the clipboard just received")
            return
        }
        // Started: from here sending > 0 keeps pasteShouldWait true, so pending can go in the same step.
        let id = nextID; nextID = nextID &+ 1; if nextID == 0 { nextID = 1 }
        sending += 1; pending = false
        receivedDigest = nil   // the peer has this side's clipboard now
        lock.unlock()
        startTransfer(id, items)
    }

    /// readQueue. `sending` was counted for this transfer.
    private func startTransfer(_ id: UInt32, _ items: [ClipItem]) {
        let chunks = ClipboardCodec.chunks(id: id, ClipboardCodec.encode(items))
        log("clipboard: sending \(clipSummary(items)) in \(chunks.count) chunk\(chunks.count == 1 ? "" : "s")")
        sendQueue.async { [self] in
            // A new transfer replaces one in progress; the receiver drops the old one when chunk 0 of this arrives.
            let waiters = active?.waiters ?? []
            if active != nil { lock.lock(); sending -= 1; lock.unlock() }
            pacer?.cancel(); pacer = nil
            active = (id, chunks, 0, waiters)
            pump()
        }
    }

    /// sendQueue. Sends the next chunk, then waits as long as it takes to send at the paced rate, at most 3 s. A
    /// transfer of one chunk goes at once. Stops when reading is no longer allowed (the host locked).
    private func pump() {
        guard var a = active else { return }
        lock.lock(); let ok = running, rate = rateBytesPerSec; lock.unlock()
        guard ok else { finishActive(); return }
        guard mayRead() else { cancelActive("the screen locked"); return }
        let c = a.chunks[a.next]
        send(c)
        a.next += 1
        active = a
        guard a.next < a.chunks.count else { finishActive(); return }
        let w = DispatchWorkItem { [weak self] in self?.pump() }
        pacer = w
        sendQueue.asyncAfter(deadline: .now() + min(3, Double(c.count + 5) / rate), execute: w)
    }

    /// sendQueue. Stops the transfer in progress, if any, with one log line.
    private func cancelActive(_ why: String) {
        guard let a = active else { return }
        log("clipboard: stopped sending after chunk \(a.next) of \(a.chunks.count): \(why)")
        finishActive()
    }

    /// sendQueue. The transfer is over (sent, replaced or stopped): release whoever waits for it.
    private func finishActive() {
        pacer?.cancel(); pacer = nil
        guard let a = active else { return }
        active = nil
        lock.lock(); sending -= 1; lock.unlock()
        let waiters = a.waiters
        waiters.forEach { $0() }
    }

    // MARK: Paste (client)

    /// Main, cheap (changeCount only): whether a Cmd-V now should wait for the clipboard to reach the peer. True when
    /// the pasteboard changed since the last poll, a poll is reading a change, or a transfer is still being sent.
    public func pasteShouldWait() -> Bool {
        lock.lock(); defer { lock.unlock() }
        return running && (pending || sending > 0 || pb.changeCount != lastSeen)
    }

    /// Reads and sends a change now (if any) and calls `done`, on any queue, once the last chunk of the transfer in
    /// progress was handed to the connection, or there is nothing to send. The caller sets its own timeout.
    public func flushForPaste(_ done: @escaping () -> Void) {
        readQueue.async { [self] in
            poll()
            sendQueue.async { [self] in
                if active != nil { active!.waiters.append(done) } else { done() }
            }
        }
    }
}
