import Foundation
import Darwin

/// Finds a hosting helper that launchd runs from another copy of Remote, or from before this copy was updated.
public enum HelperProcess {
    /// This copy's bundled helper executable (symlinks resolved), nil outside an app bundle (swift run, tests).
    static let bundledHelperPath: String? = {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app" else { return nil }
        let exe = app.appendingPathComponent("Contents/Library/LoginItems/Remote Host.app/Contents/MacOS/rhost")
        return realPath(exe.path)
    }()

    /// "version (build)" of a bundle, nil when it has no Info.plist versions.
    public static func build(of b: Bundle) -> String? {
        guard let v = b.infoDictionary?["CFBundleShortVersionString"] as? String,
              let n = b.infoDictionary?["CFBundleVersion"] as? String else { return nil }
        return "\(v) (\(n))"
    }

    /// The build of this copy's bundled helper, nil outside an app bundle.
    static let bundledHelperBuild: String? = {
        let app = Bundle.main.bundleURL
        guard app.pathExtension == "app",
              let b = Bundle(url: app.appendingPathComponent("Contents/Library/LoginItems/Remote Host.app")) else { return nil }
        return build(of: b)
    }()

    /// The path of a running `…/Remote Host.app/Contents/MacOS/rhost` of this user, started by launchd, that isn't
    /// `ours`. nil when there is none, or when `ours` is nil.
    static func foreignHelper(ours: String?) -> String? {
        guard let ours else { return nil }
        return helpers().first { $0.path != ours }?.path
    }

    /// True when launchd runs this copy's helper from before its executable was replaced (Remote.app updated in
    /// place while hosting): the process started before the file on disk was made. That old helper no longer
    /// passes the XPC code check, so it never answers.
    static func staleHelper(ours: String?) -> Bool {
        guard let ours else { return false }
        var st = stat()
        guard stat(ours, &st) == 0 else { return false }
        return helpers().contains { $0.path == ours && $0.started + 1 < st.st_ctimespec.tv_sec }
    }

    /// This user's running hosting helpers started by launchd: their executable (symlinks resolved) and start time.
    private static func helpers() -> [(path: String, started: Int)] {
        let n = proc_listallpids(nil, 0)
        guard n > 0 else { return [] }
        var pids = [pid_t](repeating: 0, count: Int(n) + 32)
        let got = pids.withUnsafeMutableBufferPointer { proc_listallpids($0.baseAddress, Int32($0.count * MemoryLayout<pid_t>.size)) }
        guard got > 0 else { return [] }
        let uid = getuid()
        var out: [(path: String, started: Int)] = []
        for pid in pids.prefix(Int(got)) where pid > 1 {
            guard let path = executablePath(pid), path.hasSuffix("Remote Host.app/Contents/MacOS/rhost") else { continue }
            var info = proc_bsdinfo()
            let sz = Int32(MemoryLayout<proc_bsdinfo>.size)
            guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, sz) == sz, info.pbi_uid == uid, info.pbi_ppid == 1 else { continue }
            out.append((realPath(path), Int(info.pbi_start_tvsec)))
        }
        return out
    }

    private static func executablePath(_ pid: pid_t) -> String? {
        var buf = [CChar](repeating: 0, count: 4 * Int(MAXPATHLEN))
        guard proc_pidpath(pid, &buf, UInt32(buf.count)) > 0 else { return nil }
        return String(cString: buf)
    }

    private static func realPath(_ p: String) -> String {
        guard let r = realpath(p, nil) else { return p }
        defer { free(r) }
        return String(cString: r)
    }
}
