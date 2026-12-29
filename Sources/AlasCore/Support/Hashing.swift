import Foundation
import CryptoKit
import Security

/// SHA-256 helpers for patch bundles, lockfiles and state hashes.
public enum Hashing {
    public static func sha256Hex(_ data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func sha256Hex(_ string: String) -> String {
        sha256Hex(Data(string.utf8))
    }
}

/// Cryptographically secure random token generation (session bearer token).
public enum SecureToken {
    /// 32 random bytes rendered as 64 lowercase hex characters.
    public static func generateHex(byteCount: Int = 32) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        let status = SecRandomCopyBytes(kSecRandomDefault, byteCount, &bytes)
        if status != errSecSuccess {
            var generator = SystemRandomNumberGenerator()
            for index in 0..<byteCount {
                bytes[index] = UInt8.random(in: 0...255, using: &generator)
            }
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }
}
