import AppKit
import Shared
import Pairing
import HostServiceAPI

// Command-line tools of the Remote executable, for dev runs and tests (they don't start the UI or a session):
//
//   Remote --host-service status            one status snapshot from the helper, as JSON (over XPC)
//   Remote --host-service watch [S]         print every pushed snapshot for S seconds (default 10)
//   Remote --host-service disconnect        end the session on this Mac's helper
//   Remote --host-service bring-windows
//   Remote --host-service open-pairing      open a pairing window; prints its info (the code only in dev-tools builds)
//   Remote --host-service close-pairing
//   Remote --host-service request screenRecording|accessibility   (shows the system prompt on the helper)
//   Remote --host-service state             HostService's view: SMAppService status, dev agent, snapshot
//   Remote --host-service enable|disable    register/unregister the SMAppService agent (turns hosting on/off)
//   Remote --pair-cli HOST[:PORT] --code C  pair with a Mac that shows code C (test plan); prints the record (dev tools)
//   Remote --unpair-cli PEER_ID             Settings › Paired Macs › Unpair: tell the peer (5 s), then remove locally
//   Remote --pairs list                     this Mac's pair records (no keys), as JSON
//   Remote --pairs me                       this Mac's device identity, as JSON
//   Remote --pairs allow PEER_ID on|off     the "Can control this Mac" switch of one pair (dev tools)
//   Remote --key-probe write|write-legacy|read|remove ID   keychain access between the two apps (dev tools; KeyProbe.swift)
//   Remote --pb-write NAME TYPE FILE [TYPE FILE…]  put one item with these types on the named pasteboard NAME (dev
//                                           tools; the clipboard tests, with REMOTE_PASTEBOARD=NAME on a session)
//   Remote --pb-read NAME TYPE              that type's bytes of NAME's first item to stdout; exit 1 if it has none
//   Remote --pb-release NAME                release the named pasteboard (end of a test)
// "Dev tools": only in builds with REMOTE_DEV_TOOLS (debug builds, or DEV_TOOLS=1 scripts/bundle.sh). Release builds
// refuse them, and print pairing windows and snapshots without the code.
// The pair-store tools use the same store as the UI and the helper ($REMOTE_STATE_DIR); the helper sees changes
// through the store's change notification, as it does for the UI's.
//
// XPC needs the bundled, signed binary (build/Remote.app/Contents/MacOS/Remote): the helper only accepts
// dev.remote.rclient. Exit status: 0 on success, 1 on failure.

enum ToolMode {
    /// Runs a tool mode if the arguments ask for one, and never returns then.
    static func runIfRequested() {
        let args = Array(CommandLine.arguments.dropFirst())
        if let i = args.firstIndex(of: "--host-service") { hostService(Array(args[(i + 1)...])) }
        if let i = args.firstIndex(of: "--pair-cli") { pairCLI(Array(args[(i + 1)...])) }
        if let i = args.firstIndex(of: "--unpair-cli") { unpairCLI(Array(args[(i + 1)...])) }
        if let i = args.firstIndex(of: "--pairs") { pairsTool(Array(args[(i + 1)...])) }
        #if REMOTE_DEV_TOOLS
        if let i = args.firstIndex(of: "--key-probe") { KeyProbe.run(Array(args[(i + 1)...])) }
        #endif
        for t in ["--pb-write", "--pb-read", "--pb-release"] {
            if let i = args.firstIndex(of: t) { pasteboardTool(t, Array(args[(i + 1)...])) }
        }
    }

    private static func out(_ s: String) { FileHandle.standardOutput.write((s + "\n").data(using: .utf8)!) }

    private static func json<T: Encodable>(_ v: T) -> String {
        let e = JSONEncoder()
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        e.dateEncodingStrategy = .iso8601
        return String(data: (try? e.encode(v)) ?? Data(), encoding: .utf8) ?? "?"
    }

    private static func fail(_ s: String) -> Never { log("remote: \(s)"); exit(1) }

    /// Release builds don't print pairing codes: a code on stdout lets any local process pair a Mac without a click.
    private static func shown(_ i: PairingWindowInfo) -> PairingWindowInfo {
        #if REMOTE_DEV_TOOLS
        return i
        #else
        var r = i; r.code = ""; return r
        #endif
    }
    private static func shown(_ s: HostStatusSnapshot) -> HostStatusSnapshot {
        var r = s; r.pairing = s.pairing.map(shown); return r
    }

    private static func shown(_ st: HostingState) -> HostingState {
        switch st {
        case .on(let s): return .on(shown(s))
        case .devAgent(let s): return .devAgent(s.map(shown))
        default: return st
        }
    }

    private static func devOnly(_ what: String) -> Never {
        fail("\(what) is a test tool, only in debug builds or DEV_TOOLS=1 scripts/bundle.sh")
    }

    private static func hostService(_ a: [String]) -> Never {
        let c = HostXPCClient()
        let cmd = a.first ?? "status"
        // Fire-and-forget calls: a snapshot round trip after them, so they are delivered before we exit.
        func thenSnapshot() {
            c.snapshot { r in
                switch r {
                case .success(let s): out(json(shown(s))); exit(0)
                case .failure(let e): fail("\(e.localizedDescription)")
                }
            }
        }
        if cmd != "watch" {
            DispatchQueue.main.asyncAfter(deadline: .now() + 10) { fail("no answer from the helper within 10 s") }
        }
        DispatchQueue.main.async {
            switch cmd {
            case "status": thenSnapshot()
            case "watch":
                let secs = Double(a.dropFirst().first ?? "") ?? 10
                c.onSnapshot = { s in out(json(shown(s))) }
                c.subscribe()
                DispatchQueue.main.asyncAfter(deadline: .now() + secs) { exit(0) }
            case "disconnect": c.disconnectSession(); thenSnapshot()
            case "bring-windows": c.bringWindowsHere(); thenSnapshot()
            case "close-pairing": c.closePairing(); thenSnapshot()
            case "open-pairing":
                c.openPairing { r in
                    switch r {
                    case .success(let i): out(json(shown(i))); exit(0)
                    case .failure(let e): fail(e.localizedDescription)
                    }
                }
            case "request":
                guard let p = a.dropFirst().first.flatMap(HostPermission.init) else { fail("usage: request screenRecording|accessibility") }
                c.requestPermission(p) { ok in out("\(p.rawValue): \(ok)"); exit(ok ? 0 : 1) }
            case "state":
                let hs = HostService.shared
                hs.onChange = { st in out("\(shown(st))") }
                out("\(shown(hs.state))")
                DispatchQueue.main.asyncAfter(deadline: .now() + 3) { out("\(shown(hs.state))"); exit(0) }
            case "enable", "disable":
                do { try HostService.shared.setHostingEnabled(cmd == "enable") } catch { fail(error.localizedDescription) }
                out("\(shown(HostService.shared.state))"); exit(0)
            default: fail("unknown command \(cmd)")
            }
        }
        dispatchMain()
    }

    private static func pairCLI(_ a: [String]) -> Never {
        #if !REMOTE_DEV_TOOLS
        devOnly("--pair-cli")
        #endif
        guard let target = a.first, let ci = a.firstIndex(of: "--code"), ci + 1 < a.count,
              let code = PairingCode.normalize(a[ci + 1]) else { fail("usage: --pair-cli HOST[:PORT] --code 123456") }
        var host = target, port = defaultPort
        if let r = target.range(of: ":", options: .backwards), let p = UInt16(target[r.upperBound...]) {
            host = String(target[..<r.lowerBound]); port = p
        }
        Task {
            do {
                let rec = try await PairingClient().pair(address: PeerAddress(kind: .manual, host: host, port: port), code: code,
                                                         me: DeviceIdentity.local(), store: PairStores.shared())
                out(json(rec))
                exit(0)
            } catch {
                fail("pairing failed: \(error)")
            }
        }
        dispatchMain()
    }

    private static func unpairCLI(_ a: [String]) -> Never {
        guard let id = a.first else { fail("usage: --unpair-cli PEER_ID") }
        let store = PairStores.shared()
        guard let rec = store.record(id) else { fail("no pairing with \(id)") }
        Task {
            let told = await PairingClient().notifyUnpair(rec, me: DeviceIdentity.local(), store: store)
            do { try store.remove(id) } catch { fail("cannot remove the pairing: \(error)") }
            out(told ? "unpaired; the peer removed us too" : "unpaired locally; the peer wasn't reached")
            exit(0)
        }
        dispatchMain()
    }

    private static func pairsTool(_ a: [String]) -> Never {
        let store = PairStores.shared()
        switch a.first ?? "list" {
        case "list": out(json(store.records()))
        case "me": out(json(DeviceIdentity.local()))
        case "allow":
            #if !REMOTE_DEV_TOOLS
            devOnly("--pairs allow")
            #endif
            guard a.count >= 3, a[2] == "on" || a[2] == "off" else { fail("usage: --pairs allow PEER_ID on|off") }
            do { try store.update(a[1]) { $0.peerMayControlMe = a[2] == "on" } } catch { fail("\(error)") }
            out(json(store.record(a[1])))
        default: fail("usage: --pairs list|me|allow PEER_ID on|off")
        }
        exit(0)
    }

    /// --pb-write / --pb-read / --pb-release: named pasteboards only, never the general one (the user's clipboard).
    private static func pasteboardTool(_ tool: String, _ a: [String]) -> Never {
        #if !REMOTE_DEV_TOOLS
        devOnly(tool)
        #endif
        guard let name = a.first, !name.isEmpty, !name.hasPrefix("Apple CFPasteboard"), name != NSPasteboard.Name.general.rawValue
        else { fail("usage: \(tool) NAME …, NAME a test pasteboard (not the general one)") }
        let pb = NSPasteboard(name: NSPasteboard.Name(name))
        switch tool {
        case "--pb-write":
            let pairs = Array(a.dropFirst())
            guard !pairs.isEmpty, pairs.count % 2 == 0 else { fail("usage: --pb-write NAME TYPE FILE [TYPE FILE…]") }
            let item = NSPasteboardItem()
            for k in stride(from: 0, to: pairs.count, by: 2) {
                guard let d = FileManager.default.contents(atPath: pairs[k + 1]) else { fail("cannot read \(pairs[k + 1])") }
                item.setData(d, forType: NSPasteboard.PasteboardType(pairs[k]))
            }
            pb.clearContents()
            guard pb.writeObjects([item]) else { fail("writing \(name) failed") }
        case "--pb-read":
            guard a.count == 2 else { fail("usage: --pb-read NAME TYPE") }
            guard let d = pb.pasteboardItems?.first?.data(forType: NSPasteboard.PasteboardType(a[1])) else { exit(1) }
            FileHandle.standardOutput.write(d)
        default:
            pb.releaseGlobally()
        }
        exit(0)
    }
}
