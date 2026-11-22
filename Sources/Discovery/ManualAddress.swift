import Foundation
import Pairing
import Shared

/// Manual entry: an IPv4 address, an IPv6 literal (bare, or `[v6]:port`), a hostname or a MagicDNS name, with an
/// optional `:port`. Stored as `{kind: manual}`.
public enum ManualAddress {
    public static func parse(_ text: String) -> PeerAddress? {
        let s = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty, !s.contains(" "), !s.contains("/") else { return nil }
        var host = s
        var port = defaultPort
        if s.hasPrefix("[") {   // [v6] or [v6]:port
            guard let close = s.firstIndex(of: "]") else { return nil }
            host = String(s[s.index(after: s.startIndex)..<close])
            let rest = s[s.index(after: close)...]
            if !rest.isEmpty {
                guard rest.hasPrefix(":"), let p = UInt16(rest.dropFirst()), p > 0 else { return nil }
                port = p
            }
        } else if s.filter({ $0 == ":" }).count == 1, let i = s.lastIndex(of: ":") {   // host:port
            host = String(s[..<i])
            guard let p = UInt16(s[s.index(after: i)...]), p > 0 else { return nil }
            port = p
        }   // two or more colons: a bare IPv6 literal
        if host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty, host.allSatisfy({ $0.isLetter || $0.isNumber || "-.:_%".contains($0) }) else { return nil }
        return PeerAddress(kind: .manual, host: host, port: port)
    }

    /// "host", "host:port", or "[v6]:port" for display; the port only when it isn't the default.
    public static func display(_ a: PeerAddress) -> String {
        guard a.port != defaultPort else { return a.host }
        return a.host.contains(":") ? "[\(a.host)]:\(a.port)" : "\(a.host):\(a.port)"
    }
}

/// True for a name or address that is on the local network: `.local`, `.lan`, `.home.arpa`, `.internal`, a name
/// without dots, loopback, link-local and the private ranges (a trailing dot is ignored). The tailnet ranges
/// (100.64/10, fd7a:115c:a1e0::/48) are not LAN.
public func isLANAddress(_ host: String) -> Bool {
    var h = host.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: "[]"))
    if h.hasSuffix(".") { h.removeLast() }
    if isTailnetAddress(h) { return false }
    if h == "localhost" || [".local", ".lan", ".home.arpa", ".internal"].contains(where: { h.hasSuffix($0) }) { return true }
    if h.contains(":") {   // IPv6
        return h == "::1" || h.hasPrefix("fe80:") || h.hasPrefix("fc") || h.hasPrefix("fd")
    }
    let p = h.split(separator: ".").map { Int($0) }
    if p.count == 4, p.allSatisfy({ $0 != nil }) {
        let a = p[0]!, b = p[1]!
        return a == 10 || a == 127 || (a == 172 && (16...31).contains(b)) || (a == 192 && b == 168) || (a == 169 && b == 254)
    }
    return !h.contains(".")   // a bare hostname resolves on the LAN
}
