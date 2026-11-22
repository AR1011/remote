import Foundation
import Network
import CryptoKit
import Shared
import Pairing
import Discovery
import HostServiceAPI

// What the helper needs from Pairing and Discovery, behind one seam: `RealProvider` calls their APIs.
// (Admission was first tested against a fake provider here; the e2e test, scripts/e2e-pairing.sh, runs the real
// one.)

protocol PairingWindowing: AnyObject {
    var onChange: ((PairingWindowInfo?) -> Void)? { get set }
    var onEvent: ((String) -> Void)? { get set }
    /// Sent to the client in P6 (PairingHost): the public port and the tailnet addresses.
    var port: UInt16 { get set }
    var extraAddresses: [PeerAddress] { get set }
    var isOpen: Bool { get }
    func open() -> PairingWindowInfo
    func close()
    func handle(_ conn: MsgConn, firstPayload: Data, peerAddress: String, queue: DispatchQueue)
}
extension PairingHost: PairingWindowing {}

protocol Advertising: AnyObject {
    func start()
    func update(_ txt: DiscoveryTXT)
    func stop()
}
extension BonjourAdvertiser: Advertising {}

protocol HostProvider: AnyObject {
    var kind: String { get }
    var me: DeviceIdentity { get }
    var store: PairStore { get }
    /// The inner listener's parameters for the current pair set.
    func listenerParameters(pairingOpen: Bool) -> NWParameters
    func decide(type: MsgType, payload: Data, conn: NWConnection, pairingOpen: Bool) -> AuthDecision
    func suiteAllowed(_ conn: NWConnection, pairing: Bool) -> Bool
    func observeChanges(queue: DispatchQueue, _ handler: @escaping () -> Void) -> AnyObject
    func makePairingHost(lifetime: TimeInterval) -> PairingWindowing
    func makeAdvertiser(port: UInt16, txt: DiscoveryTXT) -> Advertising?
}

func makeHostProvider() -> HostProvider { RealProvider() }

final class RealProvider: HostProvider {
    let kind = "pairing"
    let me = DeviceIdentity.local()
    let store = PairStores.shared()
    /// hostQueue, like `decide`.
    private lazy var auth = HostAuthenticator(store: store, me: me)

    init() { log("pair store: \(PairStores.backend.rawValue) backend, \(store.records().count) pair(s); device \(me.deviceID)") }

    func listenerParameters(pairingOpen: Bool) -> NWParameters {
        let pairs = store.records().compactMap { r -> (PairRecord, SymmetricKey)? in
            guard let k = try? store.key(r.peerDeviceID) else { log("pair store: no key for \(r.peerDeviceID)"); return nil }
            return (r, k)
        }
        return PairTLS.listenerParameters(me: me, pairs: pairs, pairingOpen: pairingOpen)
    }

    func decide(type: MsgType, payload: Data, conn: NWConnection, pairingOpen: Bool) -> AuthDecision {
        auth.decide(type: type, payload: payload, conn: conn, pairingOpen: pairingOpen)
    }

    func suiteAllowed(_ conn: NWConnection, pairing: Bool) -> Bool { PairTLS.negotiatedSuiteAllowed(conn, pairing: pairing) }

    func observeChanges(queue: DispatchQueue, _ handler: @escaping () -> Void) -> AnyObject {
        PairStores.observeChanges(queue: queue, handler)
    }

    func makePairingHost(lifetime: TimeInterval) -> PairingWindowing { PairingHost(store: store, me: me, lifetime: lifetime) }

    func makeAdvertiser(port: UInt16, txt: DiscoveryTXT) -> Advertising? { BonjourAdvertiser(port: port, txt: txt) }
}
