import Foundation
import CryptoKit
import Security

/// Short-lived, single-use pairing ticket minted for QR codes and pairing links so the long-lived
/// Remote Control bearer token is never embedded directly in a QR image or screenshot.
struct PairingTicket: Equatable, Sendable {
    let ticket: String
    let createdAt: Date
    let expiresAt: Date
    let tokenFingerprint: String
}

/// Thread-safe in-memory store for ephemeral single-use QR pairing tickets.
///
/// Security properties:
/// - 256-bit `SecRandomCopyBytes` entropy (fail-closed if RNG fails).
/// - Strict 5-minute default TTL and bounded active set (`maxActiveTickets = 16`).
/// - Bound to the active bearer token's SHA-256 fingerprint: rotating the token immediately
///   invalidates every previously issued ticket.
/// - Constant-time byte comparison across active tickets and atomic single-use consumption
///   (replays always fail).
/// - Per-client failure rate limiting (brute-force protection).
final class PairingTicketStore: @unchecked Sendable {
    static let shared = PairingTicketStore()

    static let ticketPrefix = "ctpt_"
    static let defaultTTLSeconds: TimeInterval = 300
    static let maxActiveTickets = 16
    static let maxFailedAttemptsPerWindow = 10
    static let maxGlobalFailedAttemptsPerWindow = 40
    static let maxTrackedClients = 256
    static let failureWindowSeconds: TimeInterval = 60

    enum ExchangeError: Error, Equatable {
        case malformed
        case rateLimited
        case invalidOrExpired
        case tokenMismatch

        var httpStatus: Int {
            switch self {
            case .malformed: return 400
            case .rateLimited: return 429
            case .invalidOrExpired, .tokenMismatch: return 401
            }
        }

        var message: String {
            switch self {
            case .malformed:
                return "Missing or malformed pairing ticket."
            case .rateLimited:
                return "Too many failed pairing attempts. Try again shortly."
            case .invalidOrExpired, .tokenMismatch:
                return "Invalid, expired, or already-used pairing ticket."
            }
        }
    }

    private let lock = NSLock()
    private var active: [PairingTicket] = []
    private var failedAttempts: [String: [Date]] = [:]
    private var globalFailedAttempts: [Date] = []
    var onActiveTicketsChanged: ((Int) -> Void)?

    init() {}

    static func tokenFingerprint(_ token: String) -> String {
        let digest = SHA256.hash(data: Data(token.utf8))
        return digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    /// Mints a fresh single-use 256-bit pairing ticket bound to `token`.
    /// Returns `nil` fail-closed if `token` is empty or `SecRandomCopyBytes` fails.
    func issue(
        forToken token: String,
        ttl: TimeInterval = PairingTicketStore.defaultTTLSeconds,
        now: Date = Date()
    ) -> PairingTicket? {
        guard !token.isEmpty, ttl > 0 else { return nil }
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            return nil
        }
        let encoded = Data(bytes).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let issued = PairingTicket(
            ticket: Self.ticketPrefix + encoded,
            createdAt: now,
            expiresAt: now.addingTimeInterval(ttl),
            tokenFingerprint: Self.tokenFingerprint(token)
        )
        lock.withLock {
            pruneLocked(now: now)
            active.append(issued)
            if active.count > Self.maxActiveTickets {
                active.removeFirst(active.count - Self.maxActiveTickets)
            }
        }
        return issued
    }

    /// Atomically verifies and consumes a single-use pairing ticket, returning `currentToken` once.
    func exchange(
        ticket rawTicket: String,
        currentToken: String,
        clientKey: String = "default",
        now: Date = Date()
    ) -> Result<String, ExchangeError> {
        let trimmed = rawTicket.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !currentToken.isEmpty else { return .failure(.invalidOrExpired) }

        return lock.withLock {
            pruneLocked(now: now)
            if isRateLimitedLocked(clientKey: clientKey, now: now) {
                return .failure(.rateLimited)
            }
            guard Self.isWellFormedTicket(trimmed) else {
                recordFailureLocked(clientKey: clientKey, now: now)
                return .failure(.malformed)
            }

            let candidateBytes = Array(trimmed.utf8)
            var matchedIndex: Int?
            for (idx, entry) in active.enumerated() {
                if Self.constantTimeEqual(candidateBytes, Array(entry.ticket.utf8)) {
                    matchedIndex = idx
                }
            }
            guard let idx = matchedIndex else {
                recordFailureLocked(clientKey: clientKey, now: now)
                return .failure(.invalidOrExpired)
            }

            let consumed = active.remove(at: idx)
            let remaining = active.count
            guard consumed.expiresAt > now else {
                recordFailureLocked(clientKey: clientKey, now: now)
                return .failure(.invalidOrExpired)
            }
            let currentFP = Self.tokenFingerprint(currentToken)
            guard Self.constantTimeEqual(Array(consumed.tokenFingerprint.utf8), Array(currentFP.utf8)) else {
                recordFailureLocked(clientKey: clientKey, now: now)
                return .failure(.tokenMismatch)
            }
            let callback = onActiveTicketsChanged
            DispatchQueue.global(qos: .utility).async { callback?(remaining) }
            return .success(currentToken)
        }
    }

    /// Immediately revokes every outstanding pairing ticket.
    @discardableResult
    func revokeAll() -> Int {
        let (count, callback) = lock.withLock { () -> (Int, ((Int) -> Void)?) in
            let count = active.count
            active.removeAll()
            return (count, onActiveTicketsChanged)
        }
        callback?(0)
        return count
    }

    /// Number of currently unredeemed, unexpired pairing tickets.
    func activeCount(now: Date = Date()) -> Int {
        lock.withLock {
            pruneLocked(now: now)
            return active.count
        }
    }

    /// Number of tracked rate-limit client buckets (for bounded-memory tests).
    var trackedRateLimitBucketCount: Int {
        lock.withLock { failedAttempts.count }
    }

    /// Resets active tickets and rate-limit counters (for deterministic unit tests).
    func resetForTests() {
        lock.withLock {
            active.removeAll()
            failedAttempts.removeAll()
            globalFailedAttempts.removeAll()
        }
    }

    private func pruneLocked(now: Date) {
        active.removeAll { $0.expiresAt <= now }
        let cutoff = now.addingTimeInterval(-Self.failureWindowSeconds)
        globalFailedAttempts.removeAll { $0 <= cutoff }
        for (key, dates) in failedAttempts {
            let kept = dates.filter { $0 > cutoff }
            if kept.isEmpty {
                failedAttempts.removeValue(forKey: key)
            } else {
                failedAttempts[key] = kept
            }
        }
    }

    private func isRateLimitedLocked(clientKey: String, now: Date) -> Bool {
        let cutoff = now.addingTimeInterval(-Self.failureWindowSeconds)
        let recentGlobal = globalFailedAttempts.filter { $0 > cutoff }
        if recentGlobal.count >= Self.maxGlobalFailedAttemptsPerWindow {
            return true
        }
        let recent = (failedAttempts[clientKey] ?? []).filter { $0 > cutoff }
        return recent.count >= Self.maxFailedAttemptsPerWindow
    }

    private func recordFailureLocked(clientKey: String, now: Date) {
        globalFailedAttempts.append(now)
        if failedAttempts[clientKey] == nil, failedAttempts.count >= Self.maxTrackedClients {
            // Bounded memory: evict the oldest tracked bucket when at cap.
            if let oldestKey = failedAttempts.min(by: { ($0.value.last ?? .distantPast) < ($1.value.last ?? .distantPast) })?.key {
                failedAttempts.removeValue(forKey: oldestKey)
            }
        }
        var list = failedAttempts[clientKey] ?? []
        list.append(now)
        failedAttempts[clientKey] = list
    }

    private static func isWellFormedTicket(_ s: String) -> Bool {
        guard s.hasPrefix(ticketPrefix), (32...128).contains(s.count) else { return false }
        return s.allSatisfy { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "-" || $0 == "_") }
    }

    private static func constantTimeEqual(_ a: [UInt8], _ b: [UInt8]) -> Bool {
        guard a.count == b.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<a.count { diff |= a[i] ^ b[i] }
        return diff == 0
    }
}
