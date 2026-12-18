import Darwin
import Foundation
import dnssd

/// Only opt in the named SSH alias. Changing sshTarget is an explicit override.
struct FleetSSHRoutes: Codable, Equatable, Sendable {
    let alias: String
    let bonjour: String
    let ethernet: String
    let tailscale: String
    var bridge: String?
    var ethernetInterface: String?
    var peerBridge: String?

    var localBridge: String { bridge ?? "bridge0" }
    var remoteBridge: String { peerBridge ?? "bridge0" }
    var lan: String { ethernetInterface ?? "en0" }
}

struct FleetSSHRoute: Codable, Equatable, Sendable {
    enum Kind: String, Codable, CaseIterable, Sendable { case thunderbolt, ethernet, tailscale }
    let route: Kind
    let address: String
    let interface: String
    let target: String
    let hostKeyAlias: String

    /// Never reuse an unrelated master (which would ignore HostName and BindInterface).
    var options: [String] {
        var flags = ["-4", "-oBatchMode=yes", "-oConnectionAttempts=1", "-oConnectTimeout=2",
                     "-oStrictHostKeyChecking=yes", "-oUpdateHostKeys=no", "-oControlPath=none",
                     "-oControlMaster=no", "-oControlPersist=no", "-oHostName=\(address)",
                     "-oHostKeyAlias=\(hostKeyAlias)"]
        if route != .tailscale { flags.append("-oBindInterface=\(interface)") }
        return flags
    }

    var ssh: [String] { ["/usr/bin/ssh"] + options + ["--", target] }
}

struct FleetSSHRouter {
    typealias Kind = FleetSSHRoute.Kind
    struct Failure: LocalizedError {
        let reason: String
        var errorDescription: String? { reason }
        init(_ reason: String) { self.reason = reason }
    }

    struct Health {
        let peerBridge: String?
    }

    var directory = FleetConfigFile.directory.appendingPathComponent("routes", isDirectory: true)
    var clock: () -> Double = { Date().timeIntervalSince1970 }
    var identity: (String) -> String? = trustedName
    var discover: (String, String) -> String? = bonjourAddress
    var interface: (String) -> String? = egress
    var authenticate: (FleetSSHRoute, String) -> Health? = check

    private struct Cache: Codable {
        var profile: FleetSSHRoutes
        var route: FleetSSHRoute?
        var checked: Double
        var reconsider: Double
    }

    private static func validName(_ value: String) -> Bool {
        !value.isEmpty && value.count <= 253 && !value.hasPrefix("-")
            && value.utf8.allSatisfy { (48...57).contains($0) || (65...90).contains($0)
                || (97...122).contains($0) || [45, 46, 95].contains($0) }
    }

    private static func ipv4(_ value: String) -> [UInt8]? {
        let parts = value.split(separator: ".", omittingEmptySubsequences: false)
        let bytes = parts.compactMap { UInt8($0) }
        return bytes.count == 4 && bytes.map(String.init).joined(separator: ".") == value ? bytes : nil
    }

    private static func valid(_ p: FleetSSHRoutes) -> Bool {
        guard [p.alias, p.bonjour, p.localBridge, p.lan, p.remoteBridge].allSatisfy(validName),
              p.alias.count <= 128, p.bonjour.lowercased().hasSuffix(".local"), p.localBridge != p.lan,
              let lan = ipv4(p.ethernet), let tail = ipv4(p.tailscale) else { return false }
        let local = lan[0] == 10 || (lan[0] == 172 && (16...31).contains(lan[1])) || lan.starts(with: [192, 168])
        return local && tail[0] == 100 && (64...127).contains(tail[1])
    }

    private static func command(_ executable: String, _ args: [String], timeout: Double = 1) -> String? {
        guard let output = FleetProbeRunner.runBoundedCommand(executable, arguments: args, timeout: timeout),
              output.status == 0 else { return nil }
        return output.stdout
    }

    /// Resolve identity from the original alias, never from Bonjour or the new IP.
    private static func trustedName(_ alias: String) -> String? {
        guard let config = command("/usr/bin/ssh", ["-G", alias]) else { return nil }
        return hostIdentity(config)
    }

    static func hostIdentity(_ config: String) -> String? {
        var host: String?
        var port = 22
        for line in config.split(separator: "\n") {
            if line.hasPrefix("hostkeyalias ") {
                let name = String(line.dropFirst("hostkeyalias ".count))
                if name.lowercased() != "none" { return name }
            }
            if line.hasPrefix("hostname ") { host = String(line.dropFirst("hostname ".count)) }
            if line.hasPrefix("port ") { port = Int(line.dropFirst(5)) ?? 0 }
        }
        // A nonstandard port normally keys known_hosts by [host]:port. Never
        // accidentally substitute a port-22 identity; require a pinned alias.
        return port == 22 ? host : nil
    }

    private static func egress(_ address: String) -> String? {
        guard let output = command("/sbin/route", ["-n", "get", address]),
              let line = output.split(separator: "\n").first(where: { $0.contains("interface:") }) else { return nil }
        return line.split(whereSeparator: \.isWhitespace).last.map(String.init)
    }

    /// DNSServiceProcessResult delivers callbacks synchronously on this thread. A link-local
    /// answer from another adapter is not evidence of a Thunderbolt path.
    private static func bonjourAddress(_ name: String, _ bridge: String) -> String? {
        let index = if_nametoindex(bridge)
        guard index != 0 else { return nil }
        final class Answer {
            let index: UInt32
            var address: String?
            init(_ index: UInt32) { self.index = index }
        }
        let answer = Answer(index)
        var service: DNSServiceRef?
        let result = DNSServiceGetAddrInfo(&service, UInt32(kDNSServiceFlagsForceMulticast), index,
                                           UInt32(kDNSServiceProtocol_IPv4), name + ".", {
            _, flags, iface, error, _, address, _, context in
            guard let context, let address, error == 0, flags & UInt32(kDNSServiceFlagsAdd) != 0 else { return }
            let state = Unmanaged<Answer>.fromOpaque(context).takeUnretainedValue()
            guard iface == state.index, address.pointee.sa_family == AF_INET else { return }
            var text = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
            if getnameinfo(address, socklen_t(address.pointee.sa_len), &text, socklen_t(text.count),
                           nil, 0, NI_NUMERICHOST) == 0 {
                state.address = String(cString: text)
            }
        }, Unmanaged.passUnretained(answer).toOpaque())
        guard result == 0, let service else { return nil }
        defer { DNSServiceRefDeallocate(service) }
        var descriptor = pollfd(fd: DNSServiceRefSockFD(service), events: Int16(POLLIN), revents: 0)
        guard poll(&descriptor, 1, 650) > 0, descriptor.revents & Int16(POLLIN) != 0,
              DNSServiceProcessResult(service) == 0 else { return nil }
        return answer.address
    }

    /// This fixed read-only probe is the only remote command the selector may retry.
    private static func check(_ route: FleetSSHRoute, peerBridge: String) -> Health? {
        let probe = "printf 'route-ok\\n'; /usr/sbin/ipconfig getifaddr \(peerBridge) 2>/dev/null || :"
        guard let response = command("/usr/bin/ssh", route.options + ["--", route.target, probe], timeout: 3) else { return nil }
        let lines = response.split(separator: "\n")
        guard let marker = lines.lastIndex(of: "route-ok") else { return nil }
        let peer = lines.dropFirst(marker + 1).first.map(String.init)
        if route.route == .thunderbolt && peer != route.address { return nil }
        return Health(peerBridge: peer)
    }

    private func locked<T>(_ profile: FleetSSHRoutes, _ body: (URL) throws -> T) throws -> T {
        let worker = directory.appendingPathComponent("worker-" + profile.alias, isDirectory: true)
        guard Self.valid(profile),
              let (fd, _) = CantripPaths.openAnchoredDirectoryFD(worker, createIfMissing: true) else {
            throw Failure("Invalid fleet SSH route configuration or private cache directory.")
        }
        // Lock the stable directory, not the cache inode replaced by each atomic write.
        defer { close(fd) }
        var statInfo = stat()
        guard fstat(fd, &statInfo) == 0, statInfo.st_mode & 0o777 == 0o700 else {
            throw Failure("Fleet route cache must be private.")
        }
        let deadline = ProcessInfo.processInfo.systemUptime + 12
        while flock(fd, LOCK_EX | LOCK_NB) != 0 {
            guard errno == EWOULDBLOCK, ProcessInfo.processInfo.systemUptime < deadline else {
                throw Failure("Timed out waiting for fleet route selection.")
            }
            usleep(50_000)
        }
        return try body(worker.appendingPathComponent("route.json"))
    }

    func select(_ profile: FleetSSHRoutes, via: Kind? = nil, refresh: Bool = false) throws -> FleetSSHRoute {
        try locked(profile) { file in
            guard let key = identity(profile.alias), Self.validName(key) else {
                throw Failure("Cannot resolve the trusted SSH name for \(profile.alias).")
            }
            let now = clock()
            var cached: Cache?
            if !refresh && via == nil {
                do {
                    let previous = try ContextFile.read(Cache.self, from: file)
                    if previous?.profile == profile { cached = previous }
                } catch is DecodingError {
                    Log.write("fleet: rediscovering after malformed route cache")
                }
            }
            let unavailable = Failure("No authenticated \(via?.rawValue ?? "Thunderbolt, Ethernet or Tailscale") route to \(profile.alias).")
            if let cached, cached.route == nil, cached.checked <= now, now < cached.reconsider { throw unavailable }
            var tried = Set<String>()
            func candidate(_ kind: Kind, _ address: String?) -> FleetSSHRoute? {
                guard let address, let bytes = Self.ipv4(address) else { return nil }
                switch kind {
                case .thunderbolt: guard bytes.starts(with: [169, 254]) else { return nil }
                case .ethernet: guard address == profile.ethernet else { return nil }
                case .tailscale: guard address == profile.tailscale else { return nil }
                }
                guard !tried.contains(address), let device = interface(address), Self.validName(device) else { return nil }
                switch kind {
                case .thunderbolt: guard device == profile.localBridge else { return nil }
                case .ethernet: guard device == profile.lan else { return nil }
                case .tailscale: guard device.hasPrefix("utun") else { return nil }
                }
                return FleetSSHRoute(route: kind, address: address, interface: device, target: profile.alias, hostKeyAlias: key)
            }
            func save(_ route: FleetSSHRoute?, until: Double? = nil) throws {
                guard via == nil else { return }
                let time = clock()
                let ttl: Double = route == nil ? 4 : (route?.route == .thunderbolt ? 60 : 12)
                try ContextFile.write(Cache(profile: profile, route: route, checked: time,
                                            reconsider: until ?? time + ttl), to: file)
            }
            if let cached, let last = cached.route, last.hostKeyAlias == key, cached.checked <= now, now < cached.reconsider,
               let current = candidate(last.route, last.address), current == last {
                if now - cached.checked < 2 { return current }
                tried.insert(current.address)
                if authenticate(current, profile.remoteBridge) != nil {
                    try save(current, until: cached.reconsider)
                    return current
                }
            }
            for kind in Kind.allCases where via == nil || via == kind {
                let address: String?
                switch kind {
                case .thunderbolt: address = discover(profile.bonjour, profile.localBridge)
                case .ethernet: address = profile.ethernet
                case .tailscale: address = profile.tailscale
                }
                guard let route = candidate(kind, address) else { continue }
                tried.insert(route.address)
                guard let health = authenticate(route, profile.remoteBridge) else { continue }
                // An authenticated fallback can rediscover the bridge even when Bonjour is stale.
                if via == nil, kind != .thunderbolt,
                   let direct = candidate(.thunderbolt, health.peerBridge),
                   authenticate(direct, profile.remoteBridge) != nil {
                    try save(direct)
                    return direct
                }
                try save(route)
                return route
            }
            try save(nil)
            throw unavailable
        }
    }

    func invalidate(_ route: FleetSSHRoute, profile: FleetSSHRoutes) {
        do {
            try locked(profile) { file in
                guard let current = try ContextFile.read(Cache.self, from: file),
                      current.profile == profile, current.route == route else { return }
                try FileManager.default.removeItem(at: file)
            }
        } catch { Log.write("fleet: failed to invalidate SSH route cache") }
    }
}
