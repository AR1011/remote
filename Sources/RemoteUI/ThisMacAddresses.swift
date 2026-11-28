import SwiftUI
import AppKit
import Darwin
import Discovery
import Pairing
import Shared

/// The addresses another Mac can type under Add Mac by Address to reach this one: its `.local` name, its LAN IPv4
/// addresses and, with Tailscale running, its MagicDNS name and tailnet IPs. Loaded when shown.
public final class ThisMacAddresses: ObservableObject {
    struct Entry: Identifiable, Equatable { var id: String { address }; var address: String; var kind: String }
    @Published private(set) var entries: [Entry] = []
    private let localHostName: String
    private let tailscale: TailscaleListing?

    init(localHostName: String, tailscale: TailscaleListing?) {
        self.localHostName = localHostName; self.tailscale = tailscale
        entries = Self.local(localHostName)
    }

    /// Fixed (address, kind) entries, for previews and screenshots: nothing is read from this Mac.
    public init(fixed: [(String, String)]) {
        localHostName = ""; tailscale = nil; isFixed = true
        entries = fixed.map { Entry(address: $0.0, kind: $0.1) }
    }
    private var isFixed = false

    func load(port: UInt16) async {
        if isFixed { return }
        var e = Self.local(localHostName)
        let ts = await tailscale?.selfAddresses(port: port) ?? []
        e += ts.map { Entry(address: $0.host, kind: "Tailscale") }
        if port != defaultPort { e = e.map { Entry(address: "\($0.address):\(port)", kind: $0.kind) } }
        let final = e
        await MainActor.run { self.entries = final }
    }

    private static func local(_ name: String) -> [Entry] {
        var e: [Entry] = []
        if !name.isEmpty { e.append(Entry(address: name + ".local", kind: "Local network")) }
        e += lanIPv4().map { Entry(address: $0, kind: "Local network") }
        return e
    }

    /// IPv4 addresses of the interfaces that are up, without loopback, link-local and Tailscale's 100.64/10.
    static func lanIPv4() -> [String] {
        var out: [String] = []
        var ifa: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifa) == 0, let first = ifa else { return [] }
        defer { freeifaddrs(ifa) }
        for p in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let i = p.pointee
            guard let sa = i.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET),
                  i.ifa_flags & UInt32(IFF_UP) != 0, i.ifa_flags & UInt32(IFF_LOOPBACK) == 0 else { continue }
            let a = sa.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
            let b0 = a >> 24, b1 = (a >> 16) & 0xff
            if b0 == 169 && b1 == 254 { continue }                 // link-local
            if b0 == 100 && (b1 & 0xc0) == 64 { continue }         // 100.64.0.0/10 (Tailscale, CGNAT)
            let s = "\(b0).\(b1).\((a >> 8) & 0xff).\(a & 0xff)"
            if !out.contains(s) { out.append(s) }
        }
        return out
    }
}

/// One row per address, each with a Copy button.
struct ThisMacAddressRows: View {
    @ObservedObject var model: ThisMacAddresses
    @State private var copied: String?

    var body: some View {
        ForEach(model.entries) { e in
            HStack(spacing: 8) {
                Text(e.address).font(.system(size: 12, design: .monospaced)).textSelection(.enabled)
                    .lineLimit(1).truncationMode(.middle)
                Text(e.kind).font(.system(size: 11)).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(e.address, forType: .string)
                    copied = e.address
                } label: {
                    Image(systemName: copied == e.address ? "checkmark" : "doc.on.doc")
                        .frame(width: 14)
                }
                .buttonStyle(.borderless)
                .help("Copy \(e.address)")
            }
        }
    }
}
