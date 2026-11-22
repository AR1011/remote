import Foundation
import Network
import Shared

/// Clients connect to a plain BSD socket on the public port, and each connection is spliced to the TLS-PSK
/// NWListener, which listens on 127.0.0.1 only.
///
/// Why: on Wi-Fi, a connection accepted by an NWListener sends at only ~110 Mbps. It is an fd-less
/// kernel flow whose send buffer stays at 128 KB: netstat Send-Q is pinned at ~131072, while connections the
/// host dials autotune to 4 MB. Setting SO_SNDBUF on the listen socket doesn't carry over. A socket accepted with
/// accept() autotunes (760-860 Mbps). On loopback the inner flow's 128 KB doesn't matter (docs/ARCHITECTURE.md,
/// "The relay"). TLS, the protocol and the client are unchanged; the relay only copies ciphertext.
/// RHOST_RELAY=0 listens with the NWListener directly, as before.
enum Relay {
    static var enabled: Bool { ProcessInfo.processInfo.environment["RHOST_RELAY"] != "0" }

    private static let lock = NSLock()
    private static var peers: [UInt16: String] = [:]   // loopback source port -> client address

    /// The client's address for a connection the inner listener accepted ("192.168.1.20:61518"), else `e` itself.
    static func describe(_ e: NWEndpoint) -> String {
        if case .hostPort(_, let p) = e {
            lock.lock(); defer { lock.unlock() }
            if let s = peers[p.rawValue] { return s }
        }
        return "\(e)"
    }

    /// Listen on `port` (IPv6 and IPv4) and splice each client to 127.0.0.1:`inner`, on a thread of its own.
    /// `bound` is called once: true when listening, false if the port stayed busy.
    ///
    /// After an rhost that listened with the NWListener directly (RHOST_RELAY=0 or a build before the relay), the
    /// port can stay unbindable for a plain socket for ~30 s after its last session (seen in bench runs; the cause,
    /// probably its flows' TIME_WAIT, is unconfirmed; SO_REUSEPORT didn't help), so the bind is retried for up to 45 s.
    static func start(port: UInt16, inner: UInt16, bound: @escaping (Bool) -> Void) {
        let t = Thread { listenLoop(port: port, inner: inner, bound: bound) }
        t.name = "relay accept"
        t.start()
    }

    private static func listenLoop(port: UInt16, inner: UInt16, bound done: (Bool) -> Void) {
        let ls = socket(AF_INET6, SOCK_STREAM, 0)
        guard ls >= 0 else { done(false); return }
        var one: Int32 = 1, zero: Int32 = 0
        setsockopt(ls, SOL_SOCKET, SO_REUSEADDR, &one, 4)
        setsockopt(ls, IPPROTO_IPV6, IPV6_V6ONLY, &zero, 4)
        var sa = sockaddr_in6()
        sa.sin6_len = UInt8(MemoryLayout<sockaddr_in6>.size)
        sa.sin6_family = sa_family_t(AF_INET6)
        sa.sin6_port = port.bigEndian
        sa.sin6_addr = in6addr_any
        var bound = false, attemptsLogged = false, err: Int32 = 0
        for attempt in 0..<180 {   // up to 45 s
            bound = withUnsafePointer(to: &sa) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(ls, $0, socklen_t(MemoryLayout<sockaddr_in6>.size)) }
            } == 0
            if bound { break }
            err = errno
            if attempt == 0 { log("relay: bind \(port): \(String(cString: strerror(err))); retrying"); attemptsLogged = true }
            usleep(250_000)
        }
        guard bound, listen(ls, 8) == 0 else {
            log("relay: \(bound ? "listen" : "bind") \(port): \(String(cString: strerror(bound ? errno : err)))"); close(ls); done(false); return
        }
        if attemptsLogged { log("relay: bound \(port)") }
        done(true)
        while true {
            var peer = sockaddr_storage()
            var len = socklen_t(MemoryLayout<sockaddr_storage>.size)
            let fd = withUnsafeMutablePointer(to: &peer) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { accept(ls, $0, &len) }
            }
            if fd < 0 {
                if errno != EINTR && errno != ECONNABORTED { log("relay: accept: \(String(cString: strerror(errno)))"); usleep(100_000) }
                continue
            }
            splice(fd, address(&peer, len), inner)
        }
    }

    private static func splice(_ fd: Int32, _ peer: String, _ inner: UInt16) {
        var one: Int32 = 1, idle: Int32 = 5, vi: Int32 = NET_SERVICE_TYPE_VI
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(fd, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        setsockopt(fd, SOL_SOCKET, SO_KEEPALIVE, &one, 4)
        setsockopt(fd, IPPROTO_TCP, TCP_KEEPALIVE, &idle, 4)        // as PairTLS.params: idle 5 s
        setsockopt(fd, SOL_SOCKET, SO_NET_SERVICE_TYPE, &vi, 4)     // as .interactiveVideo
        // Never SO_SNDBUF: setting it turns off the send buffer autotuning this relay exists for.
        let lo = socket(AF_INET, SOCK_STREAM, 0)
        setsockopt(lo, SOL_SOCKET, SO_NOSIGPIPE, &one, 4)
        setsockopt(lo, IPPROTO_TCP, TCP_NODELAY, &one, 4)
        var la = sockaddr_in()
        la.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        la.sin_family = sa_family_t(AF_INET)
        la.sin_port = inner.bigEndian
        la.sin_addr.s_addr = inet_addr("127.0.0.1")
        let r = lo < 0 ? -1 : withUnsafePointer(to: &la) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(lo, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard r == 0 else {
            log("relay: cannot reach the inner listener: \(String(cString: strerror(errno)))")
            close(fd); if lo >= 0 { close(lo) }
            return
        }
        var local = sockaddr_in()
        var ll = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &local) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(lo, $0, &ll) } }
        let key = UInt16(bigEndian: local.sin_port)
        lock.lock(); peers[key] = peer; lock.unlock()

        // One thread per direction. When either ends, both sockets are shut down so the other thread wakes
        // (shutdown still sends queued bytes, then FIN); the last one out closes both fds.
        let pairLock = NSLock()
        var running = 2
        func pump(_ from: Int32, _ to: Int32, _ name: String) {
            let t = Thread {
                var buf = [UInt8](repeating: 0, count: 256 << 10)
                loop: while true {
                    let n = buf.withUnsafeMutableBytes { read(from, $0.baseAddress, $0.count) }
                    if n <= 0 { break }
                    var off = 0
                    while off < n {
                        let w = buf.withUnsafeBytes { write(to, $0.baseAddress! + off, n - off) }
                        if w <= 0 { break loop }
                        off += w
                    }
                }
                shutdown(fd, SHUT_RDWR); shutdown(lo, SHUT_RDWR)
                pairLock.lock(); running -= 1; let last = running == 0; pairLock.unlock()
                if last {
                    close(fd); close(lo)
                    lock.lock(); peers[key] = nil; lock.unlock()
                }
            }
            t.name = name
            t.qualityOfService = .userInteractive
            t.start()
        }
        pump(fd, lo, "relay in")
        pump(lo, fd, "relay out")
    }

    /// "192.168.1.20:61518" / "[fe80::1%bridge0]:61518" (IPv4-mapped addresses shown as IPv4).
    private static func address(_ ss: inout sockaddr_storage, _ len: socklen_t) -> String {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST)), serv = [CChar](repeating: 0, count: Int(NI_MAXSERV))
        let r = withUnsafePointer(to: &ss) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getnameinfo($0, len, &host, socklen_t(host.count), &serv, socklen_t(serv.count), NI_NUMERICHOST | NI_NUMERICSERV)
            }
        }
        guard r == 0 else { return "?" }
        var h = String(cString: host)
        if h.hasPrefix("::ffff:") { h.removeFirst(7) }
        return h.contains(":") ? "[\(h)]:\(String(cString: serv))" : "\(h):\(String(cString: serv))"
    }
}
