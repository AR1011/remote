import Foundation
import Discovery
import HostServiceAPI
import Pairing

/// Everything the UI needs from the pairing layer (pairing, the store, the identity) and the hosting helper, in one
/// place.
/// Only `live()` touches the real implementations; `fake()` (Fakes.swift) never does, so the UI and the screenshot
/// harness run without a helper, a pair store or the network. In debug builds `REMOTE_FAKE_SERVICES=1` picks the
/// fakes; release builds (bundle.sh) always use `live()`.
public final class RemoteServices {
    public let store: PairStore
    public let host: HostServiceControlling
    public let pairing: PairingConnecting
    public let tailscale: TailscaleListing
    public let me: DeviceIdentity
    public let isFake: Bool
    /// The Bonjour source for PeerDirectory; nil browses nothing.
    let makeBonjour: () -> BonjourBrowsing?
    /// Calls the handler on the main queue after any process changes the pair store; returns a token to keep.
    let observeStore: (@escaping () -> Void) -> AnyObject?

    init(store: PairStore, host: HostServiceControlling, pairing: PairingConnecting, tailscale: TailscaleListing,
         me: DeviceIdentity, isFake: Bool, makeBonjour: @escaping () -> BonjourBrowsing?,
         observeStore: @escaping (@escaping () -> Void) -> AnyObject?) {
        self.store = store; self.host = host; self.pairing = pairing; self.tailscale = tailscale; self.me = me
        self.isFake = isFake; self.makeBonjour = makeBonjour; self.observeStore = observeStore
    }

    /// The real services: the pair store and identity, HostService, PairingClient, the Tailscale CLI, Bonjour.
    public static func live() -> RemoteServices {
        RemoteServices(store: PairStores.shared(), host: HostService.shared, pairing: PairingClient(),
                       tailscale: TailscaleCLI(), me: DeviceIdentity.local(), isFake: false,
                       makeBonjour: { BonjourBrowser() },
                       observeStore: { h in PairStores.observeChanges(queue: .main, h) })
    }

    /// `fake()` when REMOTE_FAKE_SERVICES=1 in a debug build, else `live()`.
    public static func fromEnvironment() -> RemoteServices {
        #if DEBUG
        if ProcessInfo.processInfo.environment["REMOTE_FAKE_SERVICES"] == "1" { return fake() }
        #endif
        return live()
    }
}
