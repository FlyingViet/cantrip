import Foundation
import Network
#if canImport(CantripCluster)
import CantripCluster

/// What counts as this Mac's local network: its Wi-Fi and Ethernet addresses. Tunnels (Tailscale and
/// other VPNs are utun interfaces), loopback, AirDrop and point-to-point links are never in the list.
enum LocalNetwork {
    /// Tests replace it.
    static var interfaces: () -> [ClusterAdoption.Interface] = system

    static func system() -> [ClusterAdoption.Interface] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0 else { return [] }
        defer { freeifaddrs(first) }
        return sequence(first: first, next: { $0?.pointee.ifa_next }).compactMap { item in
            guard let a = item?.pointee, let address = a.ifa_addr, let mask = a.ifa_netmask else { return nil }
            let flags = Int32(a.ifa_flags)
            guard String(cString: a.ifa_name).hasPrefix("en"), flags & IFF_UP != 0, flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let own = bytes(address), let bits = bytes(mask, family: address.pointee.sa_family) else { return nil }
            return ClusterAdoption.Interface(address: own, prefix: bits.reduce(0) { $0 + $1.nonzeroBitCount })
        }
    }

    private static func bytes(_ a: UnsafeMutablePointer<sockaddr>, family: sa_family_t? = nil) -> [UInt8]? {
        switch Int32(family ?? a.pointee.sa_family) {
        case AF_INET: return a.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin_addr) { Array($0) } }
        case AF_INET6: return a.withMemoryRebound(to: sockaddr_in6.self, capacity: 1) { withUnsafeBytes(of: $0.pointee.sin6_addr) { Array($0) } }
        default: return nil
        }
    }

    private static func host(_ endpoint: NWEndpoint?) -> String {
        guard case .hostPort(let host, _)? = endpoint else { return "" }
        switch host {
        case .ipv4(let a): return "\(a)"
        case .ipv6(let a): return "\(a)"
        default: return ""
        }
    }

    /// Whether both ends of an open connection are on one local network.
    static func isDirect(_ connection: NWConnection) -> Bool {
        let path = connection.currentPath
        return ClusterAdoption.isLocal(own: host(path?.localEndpoint), peer: host(path?.remoteEndpoint ?? connection.endpoint), interfaces: interfaces())
    }

    /// Tests drop loopback: a Mac reaches its own network address through it. The address rules stay.
    static var prohibited: [NWInterface.InterfaceType] = [.loopback, .cellular, .other]

    /// Plain TCP: the key exchange protects what matters, and nothing else is sent.
    static func parameters() -> NWParameters {
        let p = NWParameters.tcp
        p.prohibitedInterfaceTypes = prohibited
        p.includePeerToPeer = false
        return p
    }
}

/// One adoption connection: whole messages, and a time limit on all of it.
final class AdoptionLink: @unchecked Sendable {
    private let connection: NWConnection
    private let queue = DispatchQueue(label: "cantrip.adoption")
    private let limit: DispatchSourceTimer
    static let seconds = 30.0

    init(_ connection: NWConnection, seconds: Double = AdoptionLink.seconds) {
        self.connection = connection
        limit = DispatchSource.makeTimerSource(queue: queue)
        limit.schedule(deadline: .now() + seconds)
        limit.setEventHandler { [connection] in connection.cancel() }
        limit.resume()
    }

    deinit { close() }

    func close() {
        limit.cancel()
        connection.cancel()
    }

    /// Lets the last message leave first.
    func finish() {
        connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [self] _ in close() })
    }

    /// Opens it, and refuses anything that isn't on the local network before a byte is read or sent.
    func open() async throws {
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.stateUpdateHandler = { [connection] state in
                switch state {
                case .ready: c.resume()
                case .failed, .cancelled, .waiting: c.resume(throwing: ClusterAdoption.error("closed"))
                default: return
                }
                // The first answer is the only one.
                connection.stateUpdateHandler = nil
            }
            connection.start(queue: queue)
        }
        guard LocalNetwork.isDirect(connection) else {
            close()
            throw ClusterAdoption.error("not-local")
        }
    }

    func send(_ m: AdoptionMessage) async throws {
        let data = try ClusterAdoption.frame(m)
        try await withCheckedThrowingContinuation { (c: CheckedContinuation<Void, Error>) in
            connection.send(content: data, completion: .contentProcessed { $0 == nil ? c.resume() : c.resume(throwing: ClusterAdoption.error("closed")) })
        }
    }

    private func read(_ count: Int) async throws -> Data {
        try await withCheckedThrowingContinuation { c in
            connection.receive(minimumIncompleteLength: count, maximumLength: count) { data, _, _, _ in
                if let data, data.count == count { c.resume(returning: data) } else { c.resume(throwing: ClusterAdoption.error("closed")) }
            }
        }
    }

    /// `within`: how long a silent peer may hold the connection. Without it, the limit on all of it applies.
    func receive(within: TimeInterval? = nil) async throws -> AdoptionMessage {
        let silence = DispatchWorkItem { [connection] in connection.cancel() }
        if let within { queue.asyncAfter(deadline: .now() + within, execute: silence) } // check:allow-timer: a network deadline, cancelled as soon as the peer speaks
        defer { silence.cancel() }
        guard let count = ClusterAdoption.length(try await read(4)) else { throw ClusterAdoption.error("") }
        return try ClusterAdoption.read(try await read(count))
    }

    func ask(_ m: AdoptionMessage) async throws -> AdoptionMessage {
        try await send(m)
        return try await receive()
    }
}

/// The main device's look around: a few seconds of Bonjour, then a hello to each device that answers.
enum AdoptionFinder {
    struct Found { var offer: AdoptionOffer; var endpoint: NWEndpoint }

    /// Tests replace it where Bonjour isn't available.
    static var browse: (Double) async -> [NWEndpoint] = bonjour

    static func bonjour(_ seconds: Double) async -> [NWEndpoint] {
        let queue = DispatchQueue(label: "cantrip.adoption.browse")
        let browser = NWBrowser(for: .bonjour(type: ClusterAdoption.service, domain: "local."), using: LocalNetwork.parameters())
        return await withCheckedContinuation { c in
            let timer = DispatchSource.makeTimerSource(queue: queue)
            timer.schedule(deadline: .now() + seconds)
            timer.setEventHandler {
                timer.cancel()
                let found = browser.browseResults.map(\.endpoint)
                browser.cancel()
                c.resume(returning: found)
            }
            browser.start(queue: queue)
            timer.resume()
        }
    }

    static func find(seconds: Double) async -> [Found] {
        let endpoints = await browse(seconds).prefix(16)
        return await withTaskGroup(of: Found?.self) { group in
            for endpoint in endpoints { group.addTask { try? await hello(endpoint) } }
            return await group.reduce(into: []) { if let f = $1 { $0.append(f) } }.sorted { ($0.offer.name, $0.offer.publicKey) < ($1.offer.name, $1.offer.publicKey) }
        }
    }

    static func hello(_ endpoint: NWEndpoint) async throws -> Found {
        // One that takes the connection and says nothing doesn't hold up the others for long.
        let link = AdoptionLink(NWConnection(to: endpoint, using: LocalNetwork.parameters()), seconds: 5)
        defer { link.close() }
        try await link.open()
        guard let offer = try await link.ask(AdoptionMessage("hello")).offer, offer.isPlausible else { throw ClusterAdoption.error("") }
        return Found(offer: offer, endpoint: endpoint)
    }
}

/// "Allow adopting this device" and the mark a device keeps after it left a cluster. A file next to the
/// membership, so it exists only once it says something.
struct ClusterAdoptable {
    private struct Saved: Codable { var allowed: Bool }
    let folder: URL
    private var file: URL { folder.appendingPathComponent("adoption.json") }

    var allowed: Bool {
        guard FileManager.default.fileExists(atPath: file.path) else { return true }
        return (try? JSONDecoder().decode(Saved.self, from: Data(contentsOf: file)))?.allowed ?? false
    }

    func set(_ allowed: Bool) throws { try PrivateFile.write(Saved(allowed: allowed), to: file) }

    /// This device left or was removed: only its owner, at this device, can offer it again.
    func left() { do { try set(false) } catch { Log.write("cluster: couldn't save that this Mac left its cluster") } }
}
#endif
