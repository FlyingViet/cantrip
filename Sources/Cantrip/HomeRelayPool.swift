import Foundation

/// Exclusive-checkout pool of warm `MCPRelayClient` connections for read-only Home Views & Spaces
/// tool refreshes. Keeps local stdio and remote MCP upstreams initialized between refreshes while
/// checking out one connection per concurrent call so parallel calls never head-of-line block
/// single-threaded stdio servers.
final class HomeRelayPool: @unchecked Sendable {
    static let shared = HomeRelayPool()

    struct Key: Hashable {
        let server: String
        let socketPath: String
        let configFingerprint: String
        let credentialGeneration: UInt64
    }

    private struct Entry {
        let client: MCPRelayClient
        var lastUsedAt: Date
    }

    private let lock = NSLock()
    private var idle: [Key: [Entry]] = [:]
    private var credentialGenerations: [String: UInt64] = [:]
    private var sweepTimer: DispatchSourceTimer?
    private let timerQueue = DispatchQueue(label: "cantrip.home-relay-pool.sweep")

    /// Configurable for tests.
    var idleTTL: TimeInterval = 5 * 60
    var maxIdlePerServer: Int = HomeViews.parallelToolCalls
    var now: () -> Date = { Date() }

    /// Captures all security- and transport-relevant `MCPServer` settings (including static headers)
    /// so disabling, editing, or changing headers/tool allow-lists immediately invalidates pooled sessions.
    static func fingerprint(for server: MCPServer?) -> String {
        guard let server else { return "missing" }
        let args = server.args.joined(separator: "\u{1F}")
        let tools = (server.tools ?? []).sorted().joined(separator: ",")
        let disabledBackends = server.disabledBackends.sorted().joined(separator: ",")
        let disabledRoles = server.disabledRoles.sorted().joined(separator: ",")
        let env = server.env.keys.sorted().map { "\($0)=\(server.env[$0] ?? "")" }.joined(separator: "\u{1E}")
        let headers = server.headers
            .map { ($0.key.lowercased(), $0.value) }
            .sorted { ($0.0, $0.1) < ($1.0, $1.1) }
            .map { "\($0.0)=\($0.1)" }
            .joined(separator: "\u{1E}")
        let secretEnv = server.secretEnv.sorted().joined(separator: ",")
        let secretHeaders = server.secretHeaders.sorted().joined(separator: ",")
        return [
            server.enabled ? "1" : "0",
            server.command ?? "",
            args,
            server.cwd ?? "",
            server.url ?? "",
            server.oauth ? "1" : "0",
            tools,
            disabledBackends,
            disabledRoles,
            env,
            headers,
            secretEnv,
            secretHeaders,
            server.perSession.map { $0 ? "1" : "0" } ?? "",
            server.servedByHead ? "1" : "0",
        ].joined(separator: "|")
    }

    func call(
        server name: String,
        tool: String,
        arguments: [String: Any],
        socketPath: String,
        configFingerprint: String,
        timeouts: (open: TimeInterval, call: TimeInterval)
    ) async throws -> (text: String, isError: Bool) {
        let generation = lock.withLock { credentialGenerations[name.lowercased()] ?? 0 }
        let key = Key(
            server: name,
            socketPath: socketPath,
            configFingerprint: configFingerprint,
            credentialGeneration: generation
        )
        if let warm = checkout(for: key) {
            do {
                let result = try await warm.callTool(tool, arguments: arguments, timeout: timeouts.call)
                checkin(warm, for: key)
                return result
            } catch is CancellationError {
                warm.close()
                throw CancellationError()
            } catch {
                let wasClosed = warm.isClosed
                warm.close()
                guard wasClosed || Self.isConnectionFailure(error) else { throw error }
            }
        }

        let fresh = MCPRelayClient(
            server: name,
            tab: ChatSession.cantripHomeID,
            backend: "Cantrip views",
            path: socketPath,
            hostCapability: MCPHost.viewsCapabilityToken
        )
        do {
            try await fresh.open(timeout: timeouts.open)
            let result = try await fresh.callTool(tool, arguments: arguments, timeout: timeouts.call)
            checkin(fresh, for: key)
            return result
        } catch {
            fresh.close()
            throw error
        }
    }

    func idleCount(server name: String? = nil) -> Int {
        lock.withLock {
            guard let name else { return idle.values.reduce(0) { $0 + $1.count } }
            return idle.filter { $0.key.server == name }.values.reduce(0) { $0 + $1.count }
        }
    }

    func invalidate(server name: String) {
        let lowered = name.lowercased()
        let stale: [MCPRelayClient] = lock.withLock {
            credentialGenerations[lowered, default: 0] &+= 1
            var removed: [MCPRelayClient] = []
            for key in Array(idle.keys) where key.server.lowercased() == lowered {
                if let entries = idle.removeValue(forKey: key) {
                    removed.append(contentsOf: entries.map(\.client))
                }
            }
            if idle.isEmpty { stopSweepLocked() }
            return removed
        }
        stale.forEach { $0.close() }
    }

    func closeAll() {
        let all: [MCPRelayClient] = lock.withLock {
            for key in Array(credentialGenerations.keys) {
                credentialGenerations[key, default: 0] &+= 1
            }
            let clients = idle.values.flatMap { $0.map(\.client) }
            idle = [:]
            stopSweepLocked()
            return clients
        }
        all.forEach { $0.close() }
    }

    func sweepIdle() {
        let current = now()
        let ttl = idleTTL
        let expired: [MCPRelayClient] = lock.withLock {
            var closing: [MCPRelayClient] = []
            for key in Array(idle.keys) {
                var kept: [Entry] = []
                for entry in idle[key] ?? [] {
                    if entry.client.isClosed || current.timeIntervalSince(entry.lastUsedAt) >= ttl {
                        closing.append(entry.client)
                    } else {
                        kept.append(entry)
                    }
                }
                if kept.isEmpty {
                    idle.removeValue(forKey: key)
                } else {
                    idle[key] = kept
                }
            }
            if idle.isEmpty { stopSweepLocked() }
            return closing
        }
        expired.forEach { $0.close() }
    }

    // MARK: - Checkout / Checkin

    private func checkout(for key: Key) -> MCPRelayClient? {
        let current = now()
        let ttl = idleTTL
        let (picked, discarded): (MCPRelayClient?, [MCPRelayClient]) = lock.withLock {
            var stale: [MCPRelayClient] = []
            // Evict any entries for the same server + socket whose config fingerprint changed.
            for otherKey in Array(idle.keys)
                where otherKey.server == key.server && otherKey.socketPath == key.socketPath && otherKey != key {
                if let entries = idle.removeValue(forKey: otherKey) {
                    stale.append(contentsOf: entries.map(\.client))
                }
            }

            var selected: MCPRelayClient?
            if var list = idle[key] {
                while let entry = list.popLast() {
                    if entry.client.isClosed || current.timeIntervalSince(entry.lastUsedAt) >= ttl {
                        stale.append(entry.client)
                        continue
                    }
                    selected = entry.client
                    break
                }
                if list.isEmpty {
                    idle.removeValue(forKey: key)
                } else {
                    idle[key] = list
                }
            }
            if idle.isEmpty { stopSweepLocked() }
            return (selected, stale)
        }
        discarded.forEach { $0.close() }
        return picked
    }

    private func checkin(_ client: MCPRelayClient, for key: Key) {
        guard !client.isClosed else {
            client.close()
            return
        }
        let current = now()
        let cap = maxIdlePerServer
        let lowered = key.server.lowercased()
        let overflow: MCPRelayClient? = lock.withLock {
            // Drop clients whose credentials/config rotated while checked out in-flight.
            let currentGeneration = credentialGenerations[lowered] ?? 0
            guard cap > 0, key.credentialGeneration == currentGeneration else { return client }
            var list = idle[key] ?? []
            var evicted: MCPRelayClient?
            if list.count >= cap {
                evicted = list.removeFirst().client
            }
            list.append(Entry(client: client, lastUsedAt: current))
            idle[key] = list
            startSweepLocked()
            return evicted
        }
        overflow?.close()
    }

    private func startSweepLocked() {
        guard sweepTimer == nil else { return }
        let interval = max(0.05, min(30, idleTTL / 2))
        let timer = DispatchSource.makeTimerSource(queue: timerQueue)
        timer.schedule(deadline: .now() + interval, repeating: interval)
        timer.setEventHandler { [weak self] in
            self?.sweepIdle()
        }
        sweepTimer = timer
        timer.resume()
    }

    private func stopSweepLocked() {
        sweepTimer?.cancel()
        sweepTimer = nil
    }

    private static func isConnectionFailure(_ error: Error) -> Bool {
        guard let failure = error as? MCPRelayClient.Failure else { return false }
        if failure.message.contains("didn't answer within") { return false }
        return failure.message.contains("closed") || failure.message.contains("isn't answering")
    }
}
