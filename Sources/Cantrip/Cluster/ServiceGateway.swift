import Foundation
import Network
#if canImport(CantripCluster)
import CantripCluster

/// The coordinator's end of every service's address (design section 12): listens where the service
/// always was, on this device's loopback, and passes each request on to whichever device runs it.
/// A request that arrives during a move waits for the new device instead of failing.
final class ServiceGateway: @unchecked Sendable {
    enum Route: Equatable { case here(port: Int), there(device: String, epoch: Int) }

    static let maximumRequest = 32 * 1024 * 1024

    /// Where a service answers now; nil while it moves.
    var route: (String) -> Route? = { _ in nil }
    /// What to say when it stays away.
    var why: (String) -> String = { _ in "This service isn't running right now." }
    /// The key a request through a proxy needs for Cantrip's own API.
    var apiKey: () -> String? = { nil }
    var onListen: ((_ name: String, _ port: Int?, _ error: String?) -> Void)?
    var holdSeconds = 45.0
    var relay: ClusterRelay { .shared }

    private let queue = DispatchQueue(label: "cantrip.service-gateway")
    private var listeners: [String: (port: Int, listener: NWListener)] = [:]
    private var wanted: [String: Int] = [:]
    private var exchanges: [ObjectIdentifier: Exchange] = [:]

    func listen(_ ports: [String: Int]) {
        queue.async { [self] in
            wanted = ports
            for (name, l) in listeners where ports[name] != l.port { close(name) }
            for (name, port) in ports where listeners[name] == nil { open(name, port) }
        }
    }

    private func close(_ name: String) {
        guard let l = listeners.removeValue(forKey: name) else { return }
        l.listener.stateUpdateHandler = nil
        l.listener.cancel()
        onListen?(name, nil, nil)
    }

    private func open(_ name: String, _ port: Int) {
        guard let at = NWEndpoint.Port(rawValue: UInt16(clamping: port)) else { return }
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: at)
        guard let listener = try? NWListener(using: parameters) else { return }
        listeners[name] = (port, listener)
        listener.newConnectionHandler = { [weak self] in self?.accept(name, $0) }
        listener.stateUpdateHandler = { [weak self, weak listener] state in
            guard let self, let listener, listeners[name]?.listener === listener else { return }
            switch state {
            case .ready: onListen?(name, port, nil)
            case .failed(let error):
                listener.cancel()
                listeners[name] = nil
                onListen?(name, nil, "Port \(port) is in use by another program (\(error.localizedDescription)).")
                // The program it replaces may still be stopping.
                queue.asyncAfter(deadline: .now() + 5) { [weak self] in // check:allow-timer: a busy port is tried again while the service exists
                    guard let self, wanted[name] == port, listeners[name] == nil else { return }
                    open(name, port)
                }
            default: break
            }
        }
        listener.start(queue: queue)
    }

    /// Before a service stops: the requests its device already has may finish, for this long. New ones wait by then,
    /// because its route is gone.
    func finishRequests(_ name: String, seconds: Double) async {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            let busy = await withCheckedContinuation { c in
                queue.async { [self] in c.resume(returning: exchanges.values.contains { $0.name == name && ($0.upstream != nil || $0.call != nil) }) }
            }
            guard busy else { return }
            try? await Task.sleep(for: .milliseconds(20)) // check:allow-timer: looks again until the requests end or the limit is over
        }
    }

    // MARK: One request

    private final class Exchange {
        let name: String, client: NWConnection
        var head = "", method = "", bytes = Data()
        var answered = false, over = false
        var continued = false
        var until = Date.distantPast
        var upstream: NWConnection?
        var call: String?
        init(_ name: String, _ client: NWConnection) { (self.name, self.client) = (name, client) }
    }

    private func accept(_ name: String, _ client: NWConnection) {
        let x = Exchange(name, client)
        exchanges[ObjectIdentifier(x)] = x
        client.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled: self?.end(x)
            default: break
            }
        }
        client.start(queue: queue)
        read(x, Data())
    }

    private func end(_ x: Exchange) {
        guard !x.over else { return }
        x.over = true
        exchanges[ObjectIdentifier(x)] = nil
        x.upstream?.cancel()
        if let call = x.call { relay.stop(call) }
        x.client.cancel()
    }

    private func read(_ x: Exchange, _ buffer: Data) {
        x.client.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self, !x.over else { return }
            let all = buffer + (data ?? Data())
            guard all.count <= Self.maximumRequest + HTTPRequest.maximumHeaderBytes else { return say(x, 413, "Requests to a service are limited to 32 MB.") }
            if let split = all.range(of: Data("\r\n\r\n".utf8)) {
                let head = String(decoding: all[..<split.lowerBound], as: UTF8.self), lower = head.lowercased()
                if lower.contains("\r\ntransfer-encoding:") { return say(x, 411, "Send the body with a Content-Length.") }
                if lower.contains("\r\nexpect:"), !x.continued {
                    x.continued = true
                    x.client.send(content: Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), completion: .contentProcessed { _ in })
                }
                let lines = head.components(separatedBy: "\r\n")
                let first = lines[0].split(separator: " ")
                guard first.count == 3, first[2].hasPrefix("HTTP/1.") else { return say(x, 400, "Malformed HTTP request.") }
                x.method = String(first[0])
                var headers: [String: String] = [:]
                for line in lines.dropFirst() {
                    guard let colon = line.firstIndex(of: ":") else { return say(x, 400, "Malformed HTTP request.") }
                    let key = line[..<colon].lowercased(), value = line[line.index(after: colon)...].trimmingCharacters(in: .whitespaces)
                    guard key != "content-length" || headers[key] == nil else { return say(x, 400, "Malformed HTTP request.") }
                    headers[key] = value
                }
                guard let length = Int(headers["content-length"] ?? "0"), length >= 0 else { return say(x, 400, "Malformed HTTP request.") }
                guard length <= Self.maximumRequest else { return say(x, 413, "Requests to a service are limited to 32 MB.") }
                if all.count - all.distance(from: all.startIndex, to: split.upperBound) >= length {
                    var withheld: Set<String> = ["connection", "keep-alive", "proxy-connection", "upgrade", "expect"]
                    if x.name == ClusterServices.modelAPI {
                        if let no = OpenAIEndpoint.authorize(headers, key: apiKey()) { return say(x, no.status, no.message) }
                        // Checked here; the device that runs it hears a caller of its own.
                        withheld.formUnion(["tailscale-user-login", "tailscale-user-name", "x-forwarded-for", "x-forwarded-host", "x-forwarded-proto", "forwarded", "x-real-ip", "authorization", "x-api-key"])
                    }
                    let kept = [lines[0]] + lines.dropFirst().filter { line in !withheld.contains(line.prefix { $0 != ":" }.lowercased()) }
                    x.bytes = Data((kept + ["Connection: close"]).joined(separator: "\r\n").utf8) + Data("\r\n\r\n".utf8) + all[split.upperBound...].prefix(length)
                    x.until = Date().addingTimeInterval(holdSeconds)
                    watch(x)
                    return attempt(x)
                }
            } else if all.count > HTTPRequest.maximumHeaderBytes { return say(x, 400, "Malformed HTTP request.") }
            if done || error != nil { return end(x) }
            read(x, all)
        }
    }

    /// A caller that goes away ends its request on the device too.
    private func watch(_ x: Exchange) {
        x.client.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, done, error in
            guard let self, !x.over else { return }
            // Closing only its sending half is how some clients end a request.
            if error != nil { end(x) } else if !done { watch(x) }
        }
    }

    private func attempt(_ x: Exchange) {
        guard !x.over else { return }
        (x.upstream, x.call) = (nil, nil)
        guard let route = route(x.name) else { return again(x) }
        switch route {
        case .here(let port): here(x, port)
        case .there(let device, let epoch): there(x, device, epoch)
        }
    }

    /// `sent`: the service may have acted on it, so only a request that changes nothing goes out twice.
    private func again(_ x: Exchange, sent: Bool = false) {
        guard !x.over else { return }
        guard !x.answered else { return end(x) } // Cut short, which a client sees from its length.
        guard !sent || ["GET", "HEAD"].contains(x.method) else { return say(x, 502, "The service stopped while it handled this request. Check whether it took effect before trying again.") }
        guard Date() < x.until else { return say(x, 503, why(x.name)) }
        queue.asyncAfter(deadline: .now() + 0.2) { [weak self] in self?.attempt(x) } // check:allow-timer: a held request looks again until its deadline
    }

    private func here(_ x: Exchange, _ port: Int) {
        let up = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: .tcp)
        x.upstream = up
        up.stateUpdateHandler = { [weak self] state in
            guard let self, x.upstream === up else { return }
            switch state {
            case .ready:
                up.send(content: x.bytes, completion: .contentProcessed { _ in })
                pump(x, up)
            case .waiting, .failed: // Refused: nothing was sent.
                up.cancel()
                x.upstream = nil
                again(x)
            default: break
            }
        }
        up.start(queue: queue)
    }

    private func pump(_ x: Exchange, _ up: NWConnection) {
        up.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { [weak self] data, _, done, error in
            guard let self, x.upstream === up, !x.over else { return }
            let over = done || error != nil
            if over { up.stateUpdateHandler = nil }
            guard let data, !data.isEmpty else {
                if !over { return pump(x, up) }
                return x.answered ? finish(x) : again(x, sent: true)
            }
            x.answered = true
            x.client.send(content: data, completion: .contentProcessed { [weak self] error in
                guard let self else { return }
                if error != nil { return end(x) }
                over ? finish(x) : pump(x, up)
            })
        }
    }

    private func there(_ x: Exchange, _ device: String, _ epoch: Int) {
        x.call = relay.start(device, ["kind": "service", "name": x.name, "epoch": epoch, "body": x.bytes.base64EncodedString()], later: { [weak self] chunk, go in
            guard let self else { return go(false) }
            queue.async { [self] in
                guard !x.over else { return go(false) }
                guard chunk.status == 200 else {
                    x.call = nil
                    go(false)
                    // 409: it never reached the service there.
                    return self.again(x, sent: chunk.status != 409)
                }
                if chunk.data.isEmpty { go(true); if chunk.end { x.call = nil; x.answered ? self.finish(x) : self.again(x, sent: true) }; return }
                x.answered = true
                x.client.send(content: chunk.data, completion: .contentProcessed { [weak self] error in
                    go(error == nil)
                    if error != nil { self?.end(x) } else if chunk.end { x.call = nil; self?.finish(x) }
                })
            }
        })
    }

    private func finish(_ x: Exchange) {
        guard !x.over else { return }
        x.client.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in self?.end(x) })
    }

    private func say(_ x: Exchange, _ status: Int, _ text: String) {
        guard !x.over, !x.answered else { return end(x) }
        x.answered = true
        let api = x.name == ClusterServices.modelAPI
        let body = api ? (try? JSONSerialization.data(withJSONObject: OpenAIEndpoint.errorBody(message: text, type: status < 500 ? "invalid_request_error" : "api_error", code: "service"))) ?? Data() : Data((text + "\n").utf8)
        var head = "HTTP/1.1 \(status) \(OpenAIEndpoint.reason(status))\r\nContent-Type: \(api ? "application/json" : "text/plain; charset=utf-8")\r\nContent-Length: \(body.count)\r\nCache-Control: no-store\r\nConnection: close\r\n"
        if status == 503 { head += "Retry-After: 5\r\n" }
        x.client.send(content: Data((head + "\r\n").utf8) + (x.method == "HEAD" ? Data() : body), completion: .contentProcessed { [weak self] _ in self?.finish(x) })
    }
}

extension ClusterLink {
    /// A request for a service this device runs, on the port it has here; the answer goes back as it comes.
    func service(_ id: String, _ call: [String: Any], runner: ServiceRunner = .shared) async {
        let type = "application/octet-stream"
        guard let name = call["name"] as? String, let epoch = call["epoch"] as? Int, let bytes = (call["body"] as? String).flatMap({ Data(base64Encoded: $0) }),
              let port = runner.port(name, epoch: epoch), let at = NWEndpoint.Port(rawValue: UInt16(port)) else {
            return await send(id, 409, type, Data())
        }
        let connection = NWConnection(host: "127.0.0.1", port: at, using: .tcp)
        defer { connection.cancel() }
        let ready = await withCheckedContinuation { (c: CheckedContinuation<Bool, Never>) in
            nonisolated(unsafe) var waiting: CheckedContinuation<Bool, Never>? = c // Only its own queue touches it.
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: waiting?.resume(returning: true); waiting = nil
                case .waiting, .failed, .cancelled: waiting?.resume(returning: false); waiting = nil
                default: break
                }
            }
            connection.start(queue: DispatchQueue(label: "cantrip.service-call"))
        }
        guard ready else { return await send(id, 409, type, Data()) }
        connection.send(content: bytes, completion: .contentProcessed { _ in })
        var seq = 0
        while !Task.isCancelled {
            let (data, end) = await withTaskCancellationHandler {
                await withCheckedContinuation { (c: CheckedContinuation<(Data, Bool), Never>) in
                    connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 20) { part, _, done, error in c.resume(returning: (part ?? Data(), done || error != nil)) }
                }
            } onCancel: { connection.cancel() }
            guard await sendChunk(id, seq, 200, type, data, end: end), !end else { return }
            seq += 1
        }
    }
}
#endif
