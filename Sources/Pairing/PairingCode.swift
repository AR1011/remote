import Foundation
import Security

/// The 6-digit pairing code. Never logged (only the helper's dev run prints it, with RHOST_DEV_PAIRCODE=1).
public enum PairingCode {
    /// Uniform over 000000...999999 by rejection sampling from SecRandomCopyBytes, minus the guessable ones:
    /// six repeats of one digit, 123456, 654321 and 012345.
    public static func generate() -> String {
        while true {
            var v: UInt32 = 0
            let st = withUnsafeMutableBytes(of: &v) { SecRandomCopyBytes(kSecRandomDefault, 4, $0.baseAddress!) }
            precondition(st == errSecSuccess, "SecRandomCopyBytes failed")
            // 4_294_000_000 is the largest multiple of 10^6 below 2^32; values above it would bias low codes.
            guard v < 4_294_000_000 else { continue }
            let code = String(format: "%06u", v % 1_000_000)
            if isAllowed(code) { return code }
        }
    }

    /// Strips spaces; nil unless 6 digits.
    public static func normalize(_ typed: String) -> String? {
        let s = String(typed.unicodeScalars.filter { !CharacterSet.whitespacesAndNewlines.contains($0) })
        guard s.utf8.count == 6, s.utf8.allSatisfy({ $0 >= 0x30 && $0 <= 0x39 }) else { return nil }
        return s
    }

    /// "482913" -> "482 913", for display.
    public static func formatted(_ code: String) -> String {
        guard code.count == 6 else { return code }
        return String(code.prefix(3)) + " " + String(code.suffix(3))
    }

    static func isAllowed(_ code: String) -> Bool {
        if Set(code).count == 1 { return false }
        return !["123456", "654321", "012345"].contains(code)
    }
}
