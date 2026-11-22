import Foundation
import Shared

/// Where a paired Mac can be reached, and what this Mac knows about it (pairs.json, see Storage).

public struct PeerAddress: Codable, Hashable, Sendable {
    public enum Kind: String, Codable, Sendable { case bonjour, tailnet, manual }
    public var kind: Kind
    public var host: String
    public var port: UInt16
    public init(kind: Kind, host: String, port: UInt16 = defaultPort) {
        self.kind = kind; self.host = host; self.port = port
    }
}

public struct PairRecord: Codable, Equatable, Identifiable, Sendable {
    public var id: String { peerDeviceID }
    public let peerDeviceID: String
    public var peerName: String
    public var peerModel: String?
    public let pairedAt: Date
    public var peerMayControlMe: Bool
    public var peerAllowsMe: Bool?
    public var addresses: [PeerAddress]
    public var lastConnected: Date?
    public var lastAddress: PeerAddress?
    /// What sort of Mac the peer says it is (pairing, then each session). Optional, so older records still decode.
    public var peerKind: MacKind?
    /// The icon the user chose for this Mac, on this Mac only; nil = automatic (`kind`).
    public var iconOverride: MacKind?
    /// Memberwise, for the pairing code and for fakes.
    public init(peerDeviceID: String, peerName: String, peerModel: String? = nil, pairedAt: Date = Date(),
                peerMayControlMe: Bool, peerAllowsMe: Bool? = nil, addresses: [PeerAddress] = [],
                lastConnected: Date? = nil, lastAddress: PeerAddress? = nil, peerKind: MacKind? = nil,
                iconOverride: MacKind? = nil) {
        self.peerDeviceID = peerDeviceID; self.peerName = peerName; self.peerModel = peerModel; self.pairedAt = pairedAt
        self.peerMayControlMe = peerMayControlMe; self.peerAllowsMe = peerAllowsMe; self.addresses = addresses
        self.lastConnected = lastConnected; self.lastAddress = lastAddress
        self.peerKind = peerKind; self.iconOverride = iconOverride
    }

    /// The detected kind: what the peer sent, else (a record from before kinds, or a peer that doesn't know) a guess
    /// from its model ID.
    public var kind: MacKind {
        if let k = peerKind, k != .unknown { return k }
        return MacKind.detect(model: peerModel, hasInternalBattery: false)
    }
    /// The kind whose icon is shown: the user's choice, else the detected one.
    public var shownKind: MacKind { iconOverride ?? kind }
}

extension PairStore {
    /// Stores the kind a peer just reported (session hello or ack), only when it is known and differs; a missing or
    /// unknown value never overwrites one. Returns whether it wrote.
    @discardableResult
    public func notePeerKind(_ peerID: String, _ kind: MacKind?) -> Bool {
        guard let kind, kind != .unknown, let r = record(peerID), r.peerKind != kind else { return false }
        do { try update(peerID) { $0.peerKind = kind }; return true } catch { return false }
    }
}
