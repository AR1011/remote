import Foundation
import CryptoKit
import Security
import Shared
import notify

public protocol PairStore: AnyObject, Sendable {
    func records() -> [PairRecord]
    func record(_ peerID: String) -> PairRecord?
    func key(_ peerID: String) throws -> SymmetricKey                 // 32 bytes
    func save(_ record: PairRecord, key: SymmetricKey) throws         // insert or replace (same peerID)
    /// Insert only, for a new pairing: throws `PairStoreError.exists(<existing name>)`, and changes nothing, when a
    /// record with this peer ID is already there (the check and the write are one locked step).
    func insertNew(_ record: PairRecord, key: SymmetricKey) throws
    func update(_ peerID: String, _ change: (inout PairRecord) -> Void) throws
    func remove(_ peerID: String) throws                              // record and key
}

public enum PairStoreError: Error { case notFound, keychain(OSStatus), io(String), exists(String) }

public enum PairStores {
    public enum Backend: String, Sendable { case keychain, file }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var _shared: PairStore?

    /// Backend chosen as in Storage (signing team → Keychain, ad-hoc → files; REMOTE_PAIR_STORE=file|keychain
    /// overrides it), in RemotePaths.stateDir. Logged once.
    public static func shared() -> PairStore {
        lock.lock(); defer { lock.unlock() }
        if let s = _shared { return s }
        let (b, why) = chooseBackend()
        let dir = RemotePaths.stateDir
        let s: PairStore = b == .keychain ? KeychainPairStore(directory: dir) : FilePairStore(directory: dir)
        log("pair store: \(b.rawValue) (\(why)), records in \(dir.path)")
        _shared = s
        return s
    }
    public static var backend: Backend { chooseBackend().0 }
    public static let changedNotification = "dev.remote.pairs-changed"

    /// Calls `handler` on `queue` after any process changes the store. Keep the token alive.
    public static func observeChanges(queue: DispatchQueue, _ handler: @escaping () -> Void) -> AnyObject {
        NotifyToken(name: changedNotification, queue: queue, handler)
    }

    static func postChanged() { notify_post(changedNotification) }

    static func chooseBackend() -> (Backend, String) {
        switch ProcessInfo.processInfo.environment["REMOTE_PAIR_STORE"] {
        case "file": return (.file, "REMOTE_PAIR_STORE")
        case "keychain": return (.keychain, "REMOTE_PAIR_STORE")
        default: break
        }
        if let team = signingTeam() { return (.keychain, "signed by team \(team)") }
        return (.file, "ad-hoc build")
    }

    /// The TeamIdentifier of this process's signature, nil when ad-hoc or unsigned.
    static func signingTeam() -> String? {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var st: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &st) == errSecSuccess, let st else { return nil }
        var info: CFDictionary?
        guard SecCodeCopySigningInformation(st, SecCSFlags(rawValue: kSecCSSigningInformation), &info) == errSecSuccess,
              let d = info as? [String: Any] else { return nil }
        let team = d[kSecCodeInfoTeamIdentifier as String] as? String
        return (team?.isEmpty ?? true) ? nil : team
    }
}

/// Keeps a notify(3) registration alive; cancelled when released.
final class NotifyToken {
    private var token: Int32 = NOTIFY_TOKEN_INVALID
    init(name: String, queue: DispatchQueue, _ handler: @escaping () -> Void) {
        let r = notify_register_dispatch(name, &token, queue) { _ in handler() }
        if r != NOTIFY_STATUS_OK { log("pair store: notify_register_dispatch failed (\(r))") }
    }
    deinit { if token != NOTIFY_TOKEN_INVALID { notify_cancel(token) } }
}

/// A peer ID is a UUID string. It becomes a filename and a Keychain account, so anything else is refused.
/// Canonical (upper-case) form only: on a case-insensitive volume two spellings would share one key file.
func validPeerID(_ id: String) -> Bool { UUID(uuidString: id)?.uuidString == id }

// MARK: - pairs.json (records, both backends)

/// `<dir>/pairs.json`, mode 0600, replaced atomically under an flock on `<dir>/pairs.lock`.
final class RecordFile: @unchecked Sendable {
    let dir: URL
    var url: URL { dir.appendingPathComponent("pairs.json") }
    private let mutex = NSLock()
    private struct FileBody: Codable { var version: Int; var pairs: [PairRecord] }

    init(dir: URL) { self.dir = dir }

    static let decoder: JSONDecoder = { let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d }()
    static let encoder: JSONEncoder = {
        let e = JSONEncoder(); e.dateEncodingStrategy = .iso8601; e.outputFormatting = [.prettyPrinted, .sortedKeys]; return e
    }()

    /// nil when missing (no pairs yet); throws when unreadable, so a write never replaces a file it couldn't parse.
    private func read() throws -> [PairRecord] {
        guard let d = try? Data(contentsOf: url) else {
            if FileManager.default.fileExists(atPath: url.path) { throw PairStoreError.io("cannot read \(url.path)") }
            return []
        }
        do { return try Self.decoder.decode(FileBody.self, from: d).pairs }
        catch { throw PairStoreError.io("pairs.json is not valid: \(error)") }
    }

    func all() -> [PairRecord] {
        do { return try read() } catch { log("pair store: \(error)"); return [] }
    }

    /// Read-modify-write under both locks. Posts the change notification after the write.
    func modify<T>(_ body: (inout [PairRecord]) throws -> T) throws -> T {
        mutex.lock(); defer { mutex.unlock() }
        try RemotePaths.ensureDir(dir)
        let lfd = open(dir.appendingPathComponent("pairs.lock").path, O_RDWR | O_CREAT, 0o600)
        guard lfd >= 0 else { throw PairStoreError.io("cannot open pairs.lock: \(String(cString: strerror(errno)))") }
        defer { Darwin.close(lfd) }
        flock(lfd, LOCK_EX)
        defer { flock(lfd, LOCK_UN) }
        var recs = try read()
        let before = recs
        let r = try body(&recs)
        if recs != before {
            try writeAtomically(try Self.encoder.encode(FileBody(version: 1, pairs: recs)), to: url)
            PairStores.postChanged()
        }
        return r
    }
}

/// Writes `data` to a new 0600 file next to `url`, then renames it over `url`.
func writeAtomically(_ data: Data, to url: URL) throws {
    let tmp = url.deletingLastPathComponent().appendingPathComponent(".\(url.lastPathComponent).\(UUID().uuidString)")
    let fd = open(tmp.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
    guard fd >= 0 else { throw PairStoreError.io("cannot create \(tmp.lastPathComponent): \(String(cString: strerror(errno)))") }
    let ok = data.withUnsafeBytes { p -> Bool in
        var off = 0
        while off < p.count {
            let n = write(fd, p.baseAddress! + off, p.count - off)
            if n <= 0 { return false }
            off += n
        }
        return true
    }
    fsync(fd); Darwin.close(fd)
    guard ok, rename(tmp.path, url.path) == 0 else {
        unlink(tmp.path)
        throw PairStoreError.io("cannot write \(url.lastPathComponent)")
    }
}

// MARK: - Key backends

protocol KeyVault: Sendable {
    func get(_ peerID: String) throws -> SymmetricKey
    func set(_ peerID: String, _ key: SymmetricKey, label: String) throws
    func delete(_ peerID: String) throws
}

/// `<dir>/keys/<peerDeviceID>`: the raw 32 bytes, mode 0600, in a 0700 directory.
struct FileKeyVault: KeyVault {
    let dir: URL
    func get(_ peerID: String) throws -> SymmetricKey {
        guard validPeerID(peerID) else { throw PairStoreError.notFound }
        guard let d = try? Data(contentsOf: dir.appendingPathComponent(peerID)) else { throw PairStoreError.notFound }
        guard d.count == 32 else { throw PairStoreError.io("key file for a peer has the wrong size") }
        return SymmetricKey(data: d)
    }
    func set(_ peerID: String, _ key: SymmetricKey, label: String) throws {
        try RemotePaths.ensureDir(dir)
        try writeAtomically(key.withUnsafeBytes { Data($0) }, to: dir.appendingPathComponent(peerID))
    }
    func delete(_ peerID: String) throws {
        let p = dir.appendingPathComponent(peerID).path
        if unlink(p) != 0 && errno != ENOENT { throw PairStoreError.io("cannot remove a key file: \(String(cString: strerror(errno)))") }
    }
}

/// Login-keychain generic passwords (team-signed builds only, see Storage). Not exercised by the selftest: ad-hoc
/// builds can't read their own items back after a rebuild (new cdhash, -25293).
/// Remote and Remote Host are two apps to the keychain, and an item's access list names the app that made it, so the
/// other one would get a keychain prompt (the helper, a background app, would block on it). Items are therefore made
/// with an access list that trusts both bundles (by their designated requirements, so updates keep access). An item
/// made before that (no `sharedMarker` description) is made again with that list the first time it is read.
struct KeychainKeyVault: KeyVault {
    static let service = "dev.remote.pair"
    static let sharedMarker = "Remote and Remote Host"
    private func base(_ peerID: String) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword,
         kSecAttrService as String: Self.service,
         kSecAttrAccount as String: peerID,
         kSecAttrSynchronizable as String: false]
    }
    func get(_ peerID: String) throws -> SymmetricKey {
        var q = base(peerID)
        q[kSecReturnData as String] = true
        q[kSecReturnAttributes as String] = true
        q[kSecMatchLimit as String] = kSecMatchLimitOne
        var out: CFTypeRef?
        let st = SecItemCopyMatching(q as CFDictionary, &out)
        if st == errSecItemNotFound { throw PairStoreError.notFound }
        guard st == errSecSuccess, let item = out as? [String: Any], let d = item[kSecValueData as String] as? Data else {
            throw PairStoreError.keychain(st)
        }
        guard d.count == 32 else { throw PairStoreError.io("keychain item for a peer has the wrong size") }
        let key = SymmetricKey(data: d)
        if item[kSecAttrDescription as String] as? String != Self.sharedMarker {
            let label = item[kSecAttrLabel as String] as? String ?? "Remote pairing"
            share(peerID, key, label: label)
        }
        return key
    }

    /// Makes an older item again with the shared access list, after a successful read (so this app may use it). If
    /// the shared item can't be added, the item is added again as before, so a failure here doesn't lose the key.
    private func share(_ peerID: String, _ key: SymmetricKey, label: String) {
        guard let access = Self.sharedAccess() else { return }
        let st = SecItemDelete(base(peerID) as CFDictionary)
        guard st == errSecSuccess else { log("pair store: cannot replace an older keychain item (\(st))"); return }
        do { try add(peerID, key, label: label, access: access) }
        catch {
            log("pair store: cannot add the shared keychain item (\(error)); adding it as before")
            try? add(peerID, key, label: label, access: nil)
            return
        }
        log("pair store: the keychain item for \(peerID) is now shared by Remote and Remote Host")
    }

    func set(_ peerID: String, _ key: SymmetricKey, label: String) throws {
        // Delete, then add: an update would keep an older item's access list.
        let st = SecItemDelete(base(peerID) as CFDictionary)
        guard st == errSecSuccess || st == errSecItemNotFound else { throw PairStoreError.keychain(st) }
        let access = Self.sharedAccess()
        do { try add(peerID, key, label: label, access: access) }
        catch where access != nil { try add(peerID, key, label: label, access: nil) }
    }

    private func add(_ peerID: String, _ key: SymmetricKey, label: String, access: SecAccess?) throws {
        var q = base(peerID)
        q[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
        q[kSecAttrLabel as String] = label
        if let access {
            q[kSecAttrAccess as String] = access
            q[kSecAttrDescription as String] = Self.sharedMarker
        }
        let st = SecItemAdd(q as CFDictionary, nil)
        guard st == errSecSuccess else { throw PairStoreError.keychain(st) }
    }

    func delete(_ peerID: String) throws {
        let st = SecItemDelete(base(peerID) as CFDictionary)
        guard st == errSecSuccess || st == errSecItemNotFound else { throw PairStoreError.keychain(st) }
    }

    /// An access list trusting Remote.app and its Remote Host.app, found from this process's bundle (either one).
    /// nil outside that layout (swift run, tests), and then items get the default list (this app only).
    static func sharedAccess() -> SecAccess? {
        guard let (app, helper) = bundlePair() else { return nil }
        var apps: [SecTrustedApplication] = []
        for p in [app, helper] {
            var t: SecTrustedApplication?
            guard SecTrustedApplicationCreateFromPath(p, &t) == errSecSuccess, let t else { return nil }
            apps.append(t)
        }
        var access: SecAccess?
        guard SecAccessCreate("Remote pairing key" as CFString, apps as CFArray, &access) == errSecSuccess else { return nil }
        return access
    }

    /// (Remote.app, Remote Host.app) paths, from either bundle.
    static func bundlePair() -> (String, String)? {
        let me = Bundle.main.bundleURL.resolvingSymlinksInPath()
        let helperRel = "Contents/Library/LoginItems/Remote Host.app"
        let app: URL
        if me.lastPathComponent == "Remote Host.app" {
            app = me.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
        } else if me.pathExtension == "app" {
            app = me
        } else {
            return nil
        }
        let helper = app.appendingPathComponent(helperRel)
        let fm = FileManager.default
        guard app.pathExtension == "app", fm.fileExists(atPath: helper.path) else { return nil }
        return (app.path, helper.path)
    }
}

// MARK: - Stores

/// Records in pairs.json, keys in a KeyVault. Every write posts PairStores.changedNotification.
public class VaultPairStore: PairStore, @unchecked Sendable {
    let file: RecordFile
    let vault: KeyVault

    init(directory: URL, vault: KeyVault) {
        file = RecordFile(dir: directory)
        self.vault = vault
    }

    public func records() -> [PairRecord] { file.all() }
    public func record(_ peerID: String) -> PairRecord? { file.all().first { $0.peerDeviceID == peerID } }
    public func key(_ peerID: String) throws -> SymmetricKey { try vault.get(peerID) }

    public func save(_ record: PairRecord, key: SymmetricKey) throws {
        guard validPeerID(record.peerDeviceID) else { throw PairStoreError.io("peer ID is not a UUID") }
        guard key.bitCount == 256 else { throw PairStoreError.io("pair key must be 32 bytes") }
        // The key first, so a record never exists without its key.
        try vault.set(record.peerDeviceID, key, label: "Remote pairing: \(record.peerName)")
        try file.modify { recs in
            recs.removeAll { $0.peerDeviceID == record.peerDeviceID }
            recs.append(record)
        }
        PairStores.postChanged()   // also for a key-only change (same record, new key)
    }

    public func insertNew(_ record: PairRecord, key: SymmetricKey) throws {
        guard validPeerID(record.peerDeviceID) else { throw PairStoreError.io("peer ID is not a UUID") }
        guard key.bitCount == 256 else { throw PairStoreError.io("pair key must be 32 bytes") }
        // Under the record file's lock: the existence check, then the key, then the record (so a record never
        // exists without its key, and an existing pair's key is never touched).
        try file.modify { recs in
            if let old = recs.first(where: { $0.peerDeviceID == record.peerDeviceID }) { throw PairStoreError.exists(old.peerName) }
            try vault.set(record.peerDeviceID, key, label: "Remote pairing: \(record.peerName)")
            recs.append(record)
        }
        PairStores.postChanged()
    }

    public func update(_ peerID: String, _ change: (inout PairRecord) -> Void) throws {
        try file.modify { recs in
            guard let i = recs.firstIndex(where: { $0.peerDeviceID == peerID }) else { throw PairStoreError.notFound }
            var r = recs[i]
            change(&r)
            guard r.peerDeviceID == peerID else { throw PairStoreError.io("update may not change the peer ID") }
            recs[i] = r
        }
    }

    /// Removes the record, then the key. Removing a peer that isn't there is not an error.
    public func remove(_ peerID: String) throws {
        try file.modify { recs in recs.removeAll { $0.peerDeviceID == peerID } }
        if validPeerID(peerID) { try vault.delete(peerID) }
        PairStores.postChanged()
    }
}

/// Ad-hoc builds: keys in `<directory>/keys/<peerDeviceID>` (0600, directory 0700), records in `<directory>/pairs.json`.
public final class FilePairStore: VaultPairStore, @unchecked Sendable {
    public init(directory: URL) {
        super.init(directory: directory, vault: FileKeyVault(dir: directory.appendingPathComponent("keys", isDirectory: true)))
    }
}

/// Team-signed builds: keys in the login keychain (service dev.remote.pair), records in `<directory>/pairs.json`.
/// A key file an ad-hoc build left in `<directory>/keys` moves into the keychain when its pair is used (so pairs made
/// with a dev build keep working after installing a signed one), and is removed when the pair is made again or
/// removed: an ad-hoc helper started later would otherwise pair a new record with that old key.
public final class KeychainPairStore: VaultPairStore, @unchecked Sendable {
    private let files: FileKeyVault
    public init(directory: URL) {
        files = FileKeyVault(dir: directory.appendingPathComponent("keys", isDirectory: true))
        super.init(directory: directory, vault: KeychainKeyVault())
    }

    public override func key(_ peerID: String) throws -> SymmetricKey {
        do { return try vault.get(peerID) }
        catch PairStoreError.notFound {
            guard let rec = record(peerID), let k = try? files.get(peerID) else { throw PairStoreError.notFound }
            do {
                try vault.set(peerID, k, label: "Remote pairing: \(rec.peerName)")
                try? files.delete(peerID)
                log("pair store: moved the key file for \(rec.peerName) into the keychain")
            } catch {
                log("pair store: cannot move the key file for \(rec.peerName) into the keychain: \(error)")
            }
            return k
        }
    }

    public override func save(_ record: PairRecord, key: SymmetricKey) throws {
        try super.save(record, key: key)
        try? files.delete(record.peerDeviceID)
    }

    public override func insertNew(_ record: PairRecord, key: SymmetricKey) throws {
        try super.insertNew(record, key: key)
        try? files.delete(record.peerDeviceID)
    }

    public override func remove(_ peerID: String) throws {
        try super.remove(peerID)
        if validPeerID(peerID) { try? files.delete(peerID) }
    }
}
