import Foundation
import SystemConfiguration
import Shared

/// This Mac as a pairing peer. The device ID is created once, in device.json in the state directory, and shared by
/// the UI and the helper; the name, model, kind and LocalHostName are read from the system each time.
public struct DeviceIdentity: Codable, Equatable, Sendable {
    public let deviceID: String          // UUID string
    public var name: String              // SCDynamicStoreCopyComputerName
    public var model: String             // hw.model
    public var localHostName: String     // "Work-MBP" (without .local)
    public var kind: MacKind             // MacKind.current
    /// For fakes and tests; real code uses local().
    public init(deviceID: String, name: String, model: String, localHostName: String, kind: MacKind = .unknown) {
        self.deviceID = deviceID; self.name = name; self.model = model; self.localHostName = localHostName; self.kind = kind
    }
    /// Creates device.json on first use; honours REMOTE_STATE_DIR.
    public static func local() -> DeviceIdentity { local(stateDir: RemotePaths.stateDir) }

    /// The identity stored in `stateDir`/device.json, created there if it is missing. Two processes may race to
    /// create it: the file is created exclusively, so both end up with the same ID.
    public static func local(stateDir: URL) -> DeviceIdentity {
        let id = loadOrCreateDeviceID(stateDir.appendingPathComponent("device.json"))
        return DeviceIdentity(deviceID: id, name: SystemInfo.computerName, model: SystemInfo.model,
                              localHostName: SystemInfo.localHostName, kind: MacKind.current)
    }

    private struct DeviceFile: Codable { var deviceID: String; var createdAt: Date }

    private static func loadOrCreateDeviceID(_ url: URL) -> String {
        try? RemotePaths.ensureDir(url.deletingLastPathComponent())
        let dec = JSONDecoder(); dec.dateDecodingStrategy = .iso8601
        for _ in 0..<50 {
            if let d = try? Data(contentsOf: url) {
                if let f = try? dec.decode(DeviceFile.self, from: d), UUID(uuidString: f.deviceID) != nil { return f.deviceID }
                if !d.isEmpty {
                    // Unreadable: keep it aside for inspection and start over (this breaks existing pairings, but
                    // there's no way to recover the ID from a corrupt file).
                    try? FileManager.default.moveItem(at: url, to: url.appendingPathExtension("corrupt-\(Int(Date().timeIntervalSince1970))"))
                    continue
                }
                // Empty: another process is between creating and writing it.
                usleep(20_000); continue
            }
            let enc = JSONEncoder(); enc.dateEncodingStrategy = .iso8601; enc.outputFormatting = [.prettyPrinted, .sortedKeys]
            let f = DeviceFile(deviceID: UUID().uuidString, createdAt: Date())
            let fd = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o600)
            if fd < 0 {
                if errno == EEXIST { continue }
                log("device.json: cannot create \(url.path): \(String(cString: strerror(errno))); using a temporary ID")
                return f.deviceID
            }
            let bytes = try! enc.encode(f)
            _ = bytes.withUnsafeBytes { write(fd, $0.baseAddress, $0.count) }
            fsync(fd); Darwin.close(fd)
            return f.deviceID
        }
        log("device.json: unreadable at \(url.path); using a temporary ID")
        return UUID().uuidString
    }
}

enum SystemInfo {
    static var computerName: String {
        (SCDynamicStoreCopyComputerName(nil, nil) as String?) ?? Host.current().localizedName ?? "Mac"
    }
    static var localHostName: String {
        (SCDynamicStoreCopyLocalHostName(nil) as String?) ?? "localhost"
    }
    static var model: String {
        var size = 0
        guard sysctlbyname("hw.model", nil, &size, nil, 0) == 0, size > 0 else { return "Mac" }
        var buf = [CChar](repeating: 0, count: size)
        guard sysctlbyname("hw.model", &buf, &size, nil, 0) == 0 else { return "Mac" }
        return String(cString: buf)
    }
}

/// ~/Library/Application Support/Remote or $REMOTE_STATE_DIR
public enum RemotePaths {
    public static var stateDir: URL {
        if let d = ProcessInfo.processInfo.environment["REMOTE_STATE_DIR"], !d.isEmpty {
            return URL(fileURLWithPath: (d as NSString).expandingTildeInPath, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support/Remote", isDirectory: true)
    }

    /// Creates `dir` (and parents) if needed and makes it 0700.
    static func ensureDir(_ dir: URL) throws {
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true,
                                                attributes: [.posixPermissions: 0o700])
        chmod(dir.path, 0o700)
    }
}
