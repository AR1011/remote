import Foundation
import Network
import Security

/// Why a MsgConn closed, reported once through `onCloseReason` just before `onClose`.
/// - tls: the TLS handshake or record layer failed (PairTLS.classify tells -9864 unknown identity from -9820 bad key).
/// - network: any other NWError (refused, reset, unreachable; and `.waiting` when retryWhileWaiting is false).
/// - rejected: the host sent `helloReject`.
/// - eof: the peer closed.
/// - local: this side closed it (close(_:)), or a framing error.
public enum CloseReason: Sendable { case tls(NWError), network(NWError), rejected(HelloRejectReason), eof, local(String) }
/// What a TLS failure on a paired connection means (PairTLS.classify).
public enum ConnectFailure: Sendable { case unpaired, badKey }

/// Length-prefixed message channel over a TLS-PSK NWConnection.
public final class MsgConn {
    public let conn: NWConnection
    private let queue: DispatchQueue
    public var onMessage: ((MsgType, Data) -> Void)?
    public var onClose: ((String) -> Void)?
    /// Typed failure, called once just before onClose.
    public var onCloseReason: ((CloseReason) -> Void)?
    /// The frame length limit until `authenticated` is set. The host passes 64 KB for connections that haven't
    /// authenticated yet; the default (64 MiB) is the general limit, so it changes nothing.
    public let maxPreAuthLength: Int
    /// Set (on the connection's queue) once the first message was accepted; lifts the limit to 64 MiB.
    public var authenticated = false
    /// When false, a connection stuck in `.waiting` closes with `.network` instead of restarting every second.
    /// Pairing and unpair connections use that; sessions keep the retry.
    public var retryWhileWaiting = true
    /// With retryWhileWaiting: retry after 1, 2, 4, then every 8 s instead of every second. The client turns it on
    /// for non-LAN addresses; the default keeps today's 1 s.
    public var backoffWhileWaiting = false
    private var waitingRetries = 0
    /// Frames before authentication are at most this long (docs/PAIRING.md, "Sessions").
    public static let preAuthLimit = 64 << 10
    private var closed = false
    /// Set by closeGracefully: the reason close() reports when the connection finally ends.
    private var finishing: (CloseReason, String)?
    private let flightLock = NSLock()
    private var _inFlight = 0
    private var _sent = 0, _received = 0
    /// Bytes whose send completed (handed to the kernel) / bytes received, since the last call. For stats.
    public func takeByteCounts() -> (sent: Int, received: Int) {
        flightLock.lock(); defer { flightLock.unlock() }
        let r = (_sent, _received); _sent = 0; _received = 0
        return r
    }
    /// Bytes handed to the kernel but not yet processed. Used for backpressure.
    public var inFlightBytes: Int { flightLock.lock(); defer { flightLock.unlock() }; return _inFlight }

    public init(_ conn: NWConnection, queue: DispatchQueue, maxPreAuthLength: Int = 64 << 20) {
        self.conn = conn
        self.queue = queue
        self.maxPreAuthLength = maxPreAuthLength
    }

    public func start(onReady: (() -> Void)? = nil) {
        conn.stateUpdateHandler = { [weak self] st in
            guard let self else { return }
            switch st {
            case .ready:
                self.waitingRetries = 0
                onReady?()
                self.readHeader()
            case .failed(let e): self.close(Self.reason(e), "failed: \(e)")
            case .cancelled: self.close(.local("cancelled"), "cancelled")
            case .waiting(let e) where Self.isTLS(e):
                // Handshake rejected: not paired (any more), or keys out of sync. Retrying won't help.
                self.close(.tls(e), "TLS handshake failed (\(e)): not paired, or the pair keys don't match?")
            case .waiting(let e) where !self.retryWhileWaiting:
                self.close(.network(e), "connection waiting: \(e)")
            case .waiting(let e):
                // Network.framework only retries on path changes; a plain timeout (e.g. the host's Wi-Fi waking up)
                // would otherwise leave us stuck. Retry every second.
                let delay = self.backoffWhileWaiting ? min(8, 1 << min(self.waitingRetries, 3)) : 1
                self.waitingRetries += 1
                log("connection waiting: \(e); retrying in \(delay)s")
                self.queue.asyncAfter(deadline: .now() + .seconds(delay)) { [weak self] in self?.conn.restart() }
            default: break
            }
        }
        conn.start(queue: queue)
    }

    public func send(_ type: MsgType, _ payload: Data) {
        var w = ByteWriter()
        w.u32(UInt32(payload.count + 1))
        w.u8(type.rawValue)
        w.bytes(payload)
        let n = w.data.count
        flightLock.lock(); _inFlight += n; flightLock.unlock()
        conn.send(content: w.data, completion: .contentProcessed { [weak self] err in
            guard let self else { return }
            self.flightLock.lock(); self._inFlight -= n; self._sent += n; self.flightLock.unlock()
            if let err { self.close(Self.reason(err), "send error: \(err)") }
        })
    }

    /// Sends one message, then closes once it has been handed to the network stack.
    public func sendThenClose(_ type: MsgType, _ payload: Data, reason: CloseReason, _ why: String) {
        var w = ByteWriter()
        w.u32(UInt32(payload.count + 1))
        w.u8(type.rawValue)
        w.bytes(payload)
        // Holds self until the send completed, so the close happens even if the owner let go of this MsgConn.
        conn.send(content: w.data, completion: .contentProcessed { _ in
            self.queue.async { self.close(reason, why) }
        })
    }

    /// Host: refuses the first message with `helloReject` and closes.
    public func reject(_ r: HelloRejectReason) {
        sendThenClose(.helloReject, try! JSONEncoder().encode(HelloRejectMsg(reason: r)), reason: .local("rejected: \(r.rawValue)"),
                      "rejected: \(r.rawValue)")
    }

    public func close(_ why: String) { close(.local(why), why) }

    /// Host: ends a live session so the client sees the end of the stream, not an error. It stops delivering
    /// messages, sends `end` (the client closes on it), keeps reading and dropping what the client still sends until
    /// the client has closed, then cancels; after `timeout` (an older client ignores `end`) it cancels anyway. A plain
    /// close() while the client's bytes sit unread here makes the kernel answer with a reset, which the client
    /// reports as "connection reset by peer". (A TCP half-close would do instead of `end`, but Network.framework
    /// doesn't send one on these TLS connections.)
    public func closeGracefully(_ why: String, timeout: TimeInterval = 2) {
        queue.async { [self] in
            guard !closed, finishing == nil else { return }
            finishing = (.local(why), why)
            onMessage = nil
            send(.end, Data())
            queue.asyncAfter(deadline: .now() + timeout) { [self] in close(.local(why), why) }
        }
    }

    public func close(_ reason: CloseReason, _ why: String) {
        guard !closed else { return }
        closed = true
        let (reason, why) = finishing ?? (reason, why)
        conn.cancel()
        onCloseReason?(reason)
        onClose?(why)
    }

    static func isTLS(_ e: NWError) -> Bool { if case .tls = e { return true }; return false }
    static func reason(_ e: NWError) -> CloseReason { isTLS(e) ? .tls(e) : .network(e) }

    private func readHeader() {
        conn.receive(minimumIncompleteLength: 4, maximumLength: 4) { [weak self] data, _, done, err in
            guard let self else { return }
            if let err { self.close(Self.reason(err), "recv error: \(err)"); return }
            guard let data, data.count == 4 else { self.close(done ? .eof : .local("short header"), done ? "eof" : "short header"); return }
            var r = ByteReader(data)
            let len = Int(r.u32()!)
            let limit = self.authenticated ? 64 << 20 : min(self.maxPreAuthLength, 64 << 20)
            guard len >= 1, len < limit else { self.close("bad length \(len)"); return }
            self.readBody(len)
        }
    }

    private func readBody(_ len: Int) {
        conn.receive(minimumIncompleteLength: len, maximumLength: len) { [weak self] data, _, done, err in
            guard let self else { return }
            if let err { self.close(Self.reason(err), "recv error: \(err)"); return }
            guard let data, data.count == len else { self.close(done ? .eof : .local("short body"), done ? "eof" : "short body"); return }
            self.flightLock.lock(); self._received += len + 4; self.flightLock.unlock()
            let t = data[data.startIndex]
            if t == MsgType.helloReject.rawValue {
                // The host refused us; it closes right after. Reported as CloseReason.rejected, not via onMessage.
                let body = data.subdata(in: (data.startIndex + 1)..<data.endIndex)
                let r = (try? JSONDecoder().decode(HelloRejectMsg.self, from: body))?.reason ?? .badProof
                self.close(.rejected(r), "rejected by host: \(r.rawValue)")
                return
            }
            if t == MsgType.end.rawValue {
                // The host ended the session and waits for us to close (closeGracefully): the same as its eof.
                self.close(.eof, "eof")
                return
            }
            if let type = MsgType(rawValue: t) {
                self.onMessage?(type, data.subdata(in: (data.startIndex + 1)..<data.endIndex))
            }
            self.readHeader()
        }
    }
}

public extension MsgConn {
    func sendJSON<T: Encodable>(_ type: MsgType, _ v: T) {
        send(type, try! JSONEncoder().encode(v))
    }
}
