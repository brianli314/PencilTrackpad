import CryptoKit
import Foundation

/// The pairing checks, kept free of UI and USB code so they can be tested
/// with `swift test` (see Package.swift).
enum Pairing {
    /// A new random pairing key: 32 random bytes as URL-safe base64.
    static func newKey() -> String {
        randomBytes(32).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    /// A new random challenge: 16 random bytes as hex.
    static func newNonce() -> String {
        randomBytes(16).map { String(format: "%02x", $0) }.joined()
    }

    /// What an iPad holding `key` must answer to `nonce`. Must match
    /// MacLink.hmacHex in the iPad app.
    static func proof(key: String, nonce: String) -> String {
        let mac = HMAC<SHA256>.authenticationCode(for: Data(nonce.utf8), using: SymmetricKey(data: Data(key.utf8)))
        return mac.map { String(format: "%02x", $0) }.joined()
    }

    static func isValid(proof: String, key: String, nonce: String) -> Bool {
        constantTimeEqual(proof, Self.proof(key: key, nonce: nonce))
    }

    private static func randomBytes(_ count: Int) -> Data {
        SymmetricKey(size: SymmetricKeySize(bitCount: count * 8)).withUnsafeBytes { Data($0) }
    }

    private static func constantTimeEqual(_ a: String, _ b: String) -> Bool {
        let x = Array(a.utf8), y = Array(b.utf8)
        guard x.count == y.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<x.count { diff |= x[i] ^ y[i] }
        return diff == 0
    }
}

/// 5 failed key proofs within a minute → refuse new connections for 5 minutes.
struct Limiter {
    /// Seconds from a clock that only moves forward. Tests pass their own.
    var clock: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    private var fails: [TimeInterval] = []
    private var blockedUntil: TimeInterval = 0

    init() {}
    init(clock: @escaping () -> TimeInterval) { self.clock = clock }

    var isBlocked: Bool { blockedUntil > clock() }

    /// Records a failure; returns true if this one triggered the block.
    mutating func fail() -> Bool {
        let t = clock()
        fails = fails.filter { t - $0 < 60 } + [t]
        guard fails.count >= 5 else { return false }
        blockedUntil = t + 300
        fails = []
        return true
    }

    mutating func reset() {
        fails = []
    }
}
