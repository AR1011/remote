// `swift run discovery-selftest`: the Discovery checks, run in-process on this Mac (there is no XCTest with
// Command Line Tools only). Advertises a fake host (random ID, a port other than 7878, nothing listening), browses
// for it, flips the TXT `pr`, and stops it; checks the TXT codec, the PeerDirectory merge rules and the Tailscale path
// rule; then lists this Mac's tailnet peers and prints counts only, never names or addresses.
import Foundation
import Discovery
import Pairing
import Shared

enum DiscoverySelfTest {
    static var failures = 0

    static func check(_ ok: Bool, _ what: String) {
        print("\(ok ? "PASS" : "FAIL")  \(what)")
        if !ok { failures += 1 }
    }

    /// Spins the main run loop until `cond` holds or `timeout` passes.
    static func wait(_ timeout: TimeInterval, _ cond: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while !cond() && Date() < end { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
        return cond()
    }

    static func run() -> Int32 {
        txt()
        merge()
        tailscaleRule()
        bonjourRoundTrip()
        tailscaleLive()
        print(failures == 0 ? "discovery selftest: all passed" : "discovery selftest: \(failures) failed")
        return failures == 0 ? 0 : 1
    }

    static func txt() {
        let t = DiscoveryTXT(deviceID: UUID().uuidString, name: "Test Mac ✓", localHostName: "Test-Mac", model: "Mac14,9",
                             accepting: true, pairing: false, protocolVersion: 4)
        check(DiscoveryTXT(recordData: t.recordData) == t, "TXT round trip through the wire form")
        check(DiscoveryTXT(dictionary: ["v": "2", "id": "x"]) == nil, "TXT with another txtvers is ignored")
        check(DiscoveryTXT(dictionary: ["nm": "x"]) == nil, "TXT without an id is ignored")
        // k = the Mac's kind; a value this build doesn't know, an empty one, or none is unknown.
        var s = t; s.kind = .studio
        check(DiscoveryTXT(recordData: s.recordData)?.kind == .studio && s.pairs.contains { $0 == ("k", "studio") },
              "TXT k=studio round trip")
        for (k, want) in [("laptop", MacKind.laptop), ("mini", .mini), ("imac", .imac), ("pro", .pro), ("unknown", .unknown),
                          ("vision", .unknown), ("", .unknown), ("Studio", .unknown)] {
            check(DiscoveryTXT(dictionary: ["id": "x", "k": k])?.kind == want, "TXT k=\(k.isEmpty ? "(empty)" : k) is \(want.rawValue)")
        }
        check(DiscoveryTXT(dictionary: ["id": "x"])?.kind == .unknown, "TXT without k is unknown")
    }

    static func merge() {
        let now = Date()
        func svc(_ id: String, _ hn: String, pr: Bool = false, present: Bool = true, age: TimeInterval = 0,
                 kind: MacKind = .unknown) -> BonjourService {
            BonjourService(serviceName: hn, txt: DiscoveryTXT(deviceID: id, name: hn, localHostName: hn, model: "",
                                                               accepting: true, pairing: pr, protocolVersion: 4, kind: kind),
                           host: "\(hn).local", port: 7878, present: present, lastSeen: now.addingTimeInterval(-age))
        }
        let rec = PairRecord(peerDeviceID: "A", peerName: "Studio", peerMayControlMe: false,
                             addresses: [PeerAddress(kind: .tailnet, host: "studio.tail.ts.net"),
                                         PeerAddress(kind: .manual, host: "10.0.0.5")])
        let recB = PairRecord(peerDeviceID: "B", peerName: "Mini", peerMayControlMe: true,
                              addresses: [PeerAddress(kind: .tailnet, host: "100.100.1.2")])
        let ts = [TailscalePeer(hostName: "studio", dnsName: "studio.tail.ts.net", ips: ["100.100.1.1"], online: true, path: .tailnetDirect),
                  TailscalePeer(hostName: "mini", dnsName: "mini.tail.ts.net", ips: ["100.100.1.2"], online: true, path: .tailnetRelayed),
                  TailscalePeer(hostName: "laptop", dnsName: "laptop.tail.ts.net", ips: ["100.100.1.3"], online: false, path: .tailnetUnknown)]
        let saved = [SavedMacHint(id: "S1", name: "Old", host: "Old-Mac.local"),
                     SavedMacHint(id: "S2", name: "Studio link", host: "", pairID: "A")]
        let out = PeerDirectory.merge(records: [rec, recB],
                                      bonjour: [svc("A", "Studio"), svc("N", "Neighbour", pr: true), svc("O", "Old-Mac"),
                                                svc("SELF", "Me"), svc("GONE", "Gone", present: false, age: 120)],
                                      tailscale: ts, saved: saved, selfID: "SELF", now: now)
        let byID = Dictionary(uniqueKeysWithValues: out.map { ($0.id, $0) })
        let a = byID["A"]
        check(a?.isPaired == true && a?.path == .lan, "rule 1: Bonjour id == record id is paired on the LAN")
        check(a?.addresses.map(\.host) == ["Studio.local", "studio.tail.ts.net", "100.100.1.1", "10.0.0.5"],
              "dial order: Bonjour, tailnet name, tailnet IP, manual")
        check(a?.savedID == "S2", "a paired Mac links to the SavedMac with its pairID")
        check(byID["B"]?.path == .tailnetRelayed, "rule 2: a tailnet IP match is paired on the tailnet, with its path")
        let old = byID["saved:S1"]
        check(old?.status == .savedUnpaired && old?.path == .lan && old?.deviceID == "O", "rule 3: an unpaired saved Mac links to its Bonjour host")
        check(byID["O"] == nil, "rule 3: the linked Bonjour host isn't also listed as Nearby")
        check(byID["N"]?.status == .nearby && byID["N"]?.acceptingPairing == true, "rule 4: Nearby, with pr=1")
        check(byID["SELF"] == nil, "this Mac's own advertisement is skipped")
        check(byID["GONE"] == nil, "a Bonjour host gone for more than 60 s is dropped")
        let lap = byID["ts:laptop.tail.ts.net"]
        check(lap?.status == .tailnet && lap?.path == nil, "rule 4: an offline tailnet peer is listed, with no path")
        check(byID["ts:studio.tail.ts.net"] == nil && byID["ts:mini.tail.ts.net"] == nil, "matched tailnet peers aren't listed twice")
        check(out.map(\.status).firstIndex(of: .nearby)! > out.firstIndex { $0.isPaired }!, "paired Macs come first")
        // Two adverts claim a paired Mac's id: the one at the address the record has wins, and neither is Nearby.
        var recA2 = rec
        recA2.addresses.insert(PeerAddress(kind: .bonjour, host: "Studio.local", port: 7878), at: 0)
        let twice = PeerDirectory.merge(records: [recA2], bonjour: [svc("A", "Attacker"), svc("A", "Studio")], tailscale: nil,
                                        saved: [], selfID: nil, now: now)
        check(twice.first?.addresses.first?.host == "Studio.local" && twice.count == 1,
              "two adverts with one id: the stored Bonjour address goes first, the other isn't Nearby")
        check(isLANAddress("studio.local.") && isLANAddress("mac.home.arpa") && isLANAddress("studio.lan")
              && !isLANAddress("mac.example.com") && !isLANAddress("100.100.1.1"), "LAN names: trailing dot, .lan, .home.arpa")
        let noTS = PeerDirectory.merge(records: [rec], bonjour: [], tailscale: nil, saved: [], selfID: nil, now: now)
        check(noTS.first?.path == .manual && noTS.first?.addresses.first?.host == "10.0.0.5",
              "without Bonjour or Tailscale, the manual address is dialled first")

        // Kinds: a Nearby row has its TXT kind; a paired Mac its record's (an advert only fills in for a record
        // without one); a tailnet peer is unknown; the user's choice wins for the icon.
        var recK = rec; recK.peerKind = .mini
        var recNoKind = recB; recNoKind.peerKind = nil
        let kinds = PeerDirectory.merge(records: [recK, recNoKind],
                                        bonjour: [svc("A", "Studio", kind: .studio), svc("B", "Mini", kind: .studio),
                                                  svc("N", "Neighbour", kind: .imac)],
                                        tailscale: ts, saved: [], selfID: nil, now: now)
        let k = Dictionary(uniqueKeysWithValues: kinds.map { ($0.id, $0) })
        check(k["N"]?.kind == .imac && k["N"]?.icon == .imac, "kind: a Nearby Mac shows its TXT k")
        check(k["A"]?.kind == .mini, "kind: a paired Mac keeps its record's kind over an advert's")
        check(k["B"]?.kind == .studio, "kind: an advert fills in for a record without a kind")
        check(k["ts:laptop.tail.ts.net"]?.kind == .unknown, "kind: a tailnet peer is unknown")
        var recO = recK; recO.iconOverride = .pro
        let over = PeerDirectory.merge(records: [recO], bonjour: [], tailscale: nil, saved: [], selfID: nil, now: now)
        check(over.first?.kind == .mini && over.first?.icon == .pro, "kind: the icon override wins, the detected kind stays")
    }

    static func tailscaleRule() {
        check(TailscaleCLI.path(active: true, curAddr: "1.2.3.4:41641", relay: "lhr", peerRelay: "") == .tailnetDirect,
              "Tailscale: Relay set with a CurAddr is direct")
        check(TailscaleCLI.path(active: true, curAddr: "", relay: "lhr", peerRelay: "") == .tailnetRelayed,
              "Tailscale: Active, no CurAddr, Relay set is relayed")
        check(TailscaleCLI.path(active: false, curAddr: "", relay: "lhr", peerRelay: "") == .tailnetUnknown,
              "Tailscale: not Active is unknown, never relayed")
        let json = #"""
        {"BackendState":"Running","Self":{"DNSName":"me.t.ts.net.","OS":"macOS"},"Peer":{
         "k1":{"HostName":"Mac1","DNSName":"mac1.t.ts.net.","OS":"macOS","TailscaleIPs":["100.64.0.1"],"Online":true,
               "Active":true,"Relay":"lhr","CurAddr":"","PeerRelay":"","Addrs":null},
         "k2":{"HostName":"box","DNSName":"box.t.ts.net.","OS":"linux","Online":true}}}
        """#
        let me = TailscaleCLI.parseSelf(Data(#"{"BackendState":"Running","Self":{"DNSName":"me.t.ts.net.","TailscaleIPs":["100.64.0.9","fd7a:115c:a1e0::9"]}}"#.utf8), port: 7979)
        check(me.map(\.host) == ["me.t.ts.net", "100.64.0.9", "fd7a:115c:a1e0::9"] && me.allSatisfy { $0.kind == .tailnet && $0.port == 7979 },
              "Tailscale JSON: Self addresses for P6, MagicDNS name first, on the given port")
        check(TailscaleCLI.parseSelf(Data(#"{"BackendState":"Stopped","Self":{"DNSName":"me.t.ts.net."}}"#.utf8), port: 7979).isEmpty,
              "Tailscale JSON: no Self addresses unless running")
        let p = TailscaleCLI.parse(Data(json.utf8))
        check(p?.count == 1 && p?.first?.dnsName == "mac1.t.ts.net" && p?.first?.path == .tailnetRelayed,
              "Tailscale JSON: macOS peers only, trailing dot stripped, Self excluded")
        check(TailscaleCLI.parse(Data(#"{"BackendState":"Stopped","Peer":{}}"#.utf8)) == nil,
              "Tailscale JSON: not Running gives nil")
        check(isTailnetAddress("100.101.102.103") && !isTailnetAddress("100.200.1.1") && isTailnetAddress("x.tail1.ts.net"),
              "tailnet address test")
    }

    static func bonjourRoundTrip() {
        let id = "selftest-\(UUID().uuidString)"
        let port = UInt16.random(in: 40000...49999)
        var txt = DiscoveryTXT(deviceID: id, name: "Remote selftest \(id.suffix(4))", localHostName: "remote-selftest",
                               model: "Test1,1", accepting: true, pairing: false, protocolVersion: 4)
        let adv = BonjourAdvertiser(port: port, txt: txt)
        let browser = BonjourBrowser()
        var mine: BonjourService?
        browser.onChange = { list in mine = list.first { $0.txt.deviceID == id } }
        browser.start()
        adv.start()
        let t0 = Date()
        check(wait(10) { mine?.present == true }, "Bonjour: browser sees the advertised host (\(String(format: "%.1f", Date().timeIntervalSince(t0))) s)")
        check(wait(5) { mine?.port == port }, "Bonjour: the resolved port is the advertised one")
        check(mine?.host == "remote-selftest.local" && mine?.txt.accepting == true && mine?.txt.pairing == false,
              "Bonjour: TXT fields arrive (hn, h, pr)")
        txt.pairing = true
        adv.update(txt)
        check(wait(10) { mine?.txt.pairing == true }, "Bonjour: an update() (pr=1) reaches the browser")
        adv.stop()
        check(wait(15) { mine?.present == false }, "Bonjour: stop() removes the service")
        browser.stop()
    }

    static func tailscaleLive() {
        let cli = TailscaleCLI()
        guard cli.available else { print("SKIP  Tailscale CLI not installed"); return }
        var result: [TailscalePeer]??
        Task { result = .some(await cli.peers()) }
        _ = wait(5) { result != nil }
        guard let r = result else { check(false, "Tailscale: status --json answered within 3 s"); return }
        guard let peers = r else { print("INFO  Tailscale installed but not running: section hidden"); return }
        let online = peers.filter(\.online).count
        let paths = Dictionary(grouping: peers, by: \.path).mapValues(\.count)
        print("INFO  Tailscale: \(peers.count) macOS peer(s), \(online) online, paths \(paths.map { "\($0.key.rawValue)=\($0.value)" }.sorted())")
        check(true, "Tailscale: live listing parsed")
    }
}
