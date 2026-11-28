#if REMOTE_DEV_TOOLS
import Foundation
import CryptoKit
import Security
import Shared

/// Dev tools: `Remote --key-probe …` and `rhost --key-probe …` (the same code in both apps), to check that a key one
/// app stores, the other reads without a keychain prompt. Keychain prompts are off: a read that would prompt fails
/// with -25308 (errSecInteractionNotAllowed). Use REMOTE_STATE_DIR for a throwaway record file.
///   write ID          record "probe" + a random key, the way pairing stores one
///   write-legacy ID   the same, with the keychain item made as 1.0.1 did (this app only)
///   read ID           read the key; prints its SHA-256 prefix and the item's description
///   remove ID
public enum KeyProbe {
    public static func run(_ a: [String]) -> Never {
        SecKeychainSetUserInteractionAllowed(false)
        guard a.count == 2, validPeerID(a[1]) else { print("usage: --key-probe write|write-legacy|read|remove UUID"); exit(1) }
        let id = a[1]
        let store = PairStores.shared()
        let rec = PairRecord(peerDeviceID: id, peerName: "probe", peerMayControlMe: false)
        do {
            switch a[0] {
            case "write":
                let k = SymmetricKey(size: .bits256)
                try store.save(rec, key: k)
                print("wrote \(hash(k))")
            case "write-legacy":
                let k = SymmetricKey(size: .bits256)
                try store.save(rec, key: k)   // the record; the item is then made again the old way
                var q: [String: Any] = [kSecClass as String: kSecClassGenericPassword,
                                        kSecAttrService as String: KeychainKeyVault.service,
                                        kSecAttrAccount as String: id, kSecAttrSynchronizable as String: false]
                SecItemDelete(q as CFDictionary)
                q[kSecValueData as String] = k.withUnsafeBytes { Data($0) }
                q[kSecAttrLabel as String] = "Remote pairing: probe"
                let st = SecItemAdd(q as CFDictionary, nil)
                guard st == errSecSuccess else { throw PairStoreError.keychain(st) }
                print("wrote legacy \(hash(k))")
            case "read":
                let k = try store.key(id)
                print("read \(hash(k)) description=\(description(id) ?? "-")")
            case "remove":
                try store.remove(id)
                print("removed")
            default:
                print("unknown command"); exit(1)
            }
        } catch {
            print("error: \(error)")
            exit(1)
        }
        exit(0)
    }

    static func hash(_ k: SymmetricKey) -> String {
        k.withUnsafeBytes { SHA256.hash(data: Data($0)) }.prefix(4).map { String(format: "%02x", $0) }.joined()
    }

    static func description(_ id: String) -> String? {
        let q: [String: Any] = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: KeychainKeyVault.service,
                                kSecAttrAccount as String: id, kSecReturnAttributes as String: true]
        var out: CFTypeRef?
        guard SecItemCopyMatching(q as CFDictionary, &out) == errSecSuccess, let d = out as? [String: Any] else { return nil }
        return d[kSecAttrDescription as String] as? String
    }
}
#endif
