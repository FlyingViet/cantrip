import Foundation
import Network
import XCTest
@testable import Hermes

/// Minimal TLS-PSK listener implementing `GET /health` to verify direct-address reachability
/// without Bonjour or HTTP mocks.
private final class ReachabilityTLSServer: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "cantrip-reachability-test")
    private var connections: [NWConnection] = []

    init(token: String) throws {
        let parameters = CantripLANProtocol.parameters(token: token)
        parameters.requiredLocalEndpoint = .hostPort(host: "127.0.0.1", port: .any)
        listener = try NWListener(using: parameters)
    }

    func start() async throws -> NWEndpoint.Port {
        let ready = AsyncStream<NWEndpoint.Port?> { continuation in
            listener.stateUpdateHandler = { [listener] state in
                switch state {
                case .ready: continuation.yield(listener.port); continuation.finish()
                case .failed, .cancelled: continuation.yield(nil); continuation.finish()
                default: break
                }
            }
        }
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return }
            self.connections.append(connection)
            connection.start(queue: self.queue)
            self.receive(on: connection, buffer: Data())
        }
        listener.start(queue: queue)
        for await port in ready { return try XCTUnwrap(port, "Test TLS-PSK listener failed") }
        throw XCTSkip("Listener never reported a state")
    }

    func stop() {
        listener.cancel()
        queue.sync { connections.forEach { $0.cancel() } }
    }

    private func receive(on connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, complete, error in
            guard let self else { return }
            var next = buffer
            if let data { next.append(data) }
            guard let end = next.range(of: Data("\r\n\r\n".utf8)) else {
                if !complete, error == nil { self.receive(on: connection, buffer: next) }
                return
            }
            let head = String(decoding: next[..<end.lowerBound], as: UTF8.self)
            let target = head.split(separator: " ").dropFirst().first.map(String.init) ?? ""
            let path = target.split(separator: "?").first.map(String.init) ?? target
            let (status, body) = path == "/health"
                ? ("200 OK", #"{"status":"ok"}"#)
                : ("404 Not Found", #"{"error":"not found"}"#)
            let response = "HTTP/1.1 \(status)\r\nContent-Type: application/json\r\n"
                + "Content-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            connection.send(content: Data(response.utf8), isComplete: true, completion: .contentProcessed { _ in })
        }
    }
}

private final class ReachabilityURLProtocol: URLProtocol {
    nonisolated(unsafe) static var handler: ((URLRequest) async throws -> (Int, Data))?
    private var responseTask: Task<Void, Never>?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() { responseTask?.cancel() }

    override func startLoading() {
        let request = self.request
        responseTask = Task {
            do {
                guard let handler = Self.handler, let url = request.url else {
                    throw URLError(.cannotConnectToHost)
                }
                let (status, data) = try await handler(request)
                guard !Task.isCancelled else { return }
                let response = HTTPURLResponse(
                    url: url, statusCode: status, httpVersion: "HTTP/1.1",
                    headerFields: ["Content-Type": "application/json"]
                )!
                self.client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                self.client?.urlProtocol(self, didLoad: data)
                self.client?.urlProtocolDidFinishLoading(self)
            } catch {
                guard !Task.isCancelled else { return }
                self.client?.urlProtocol(self, didFailWithError: error)
            }
        }
    }
}

@MainActor
final class CantripServerReachabilityTests: XCTestCase {
    private func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [ReachabilityURLProtocol.self]
        let session = URLSession(configuration: config)
        addTeardownBlock { @MainActor in
            session.invalidateAndCancel()
            ReachabilityURLProtocol.handler = nil
        }
        return session
    }

    func testDotStateShowsGreenForSelectedConnectedAndAnyOnlineUnselectedServer() {
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: true, connectionState: .connected, missingCredential: false, reachability: nil
            ),
            .online
        )
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: true, connectionState: .reconnecting, missingCredential: false, reachability: nil
            ),
            .reconnecting
        )
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: true, connectionState: .disconnected, missingCredential: false, reachability: nil
            ),
            .offline
        )
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: false, connectionState: .connected, missingCredential: false,
                reachability: .online(route: "Direct")
            ),
            .online
        )
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: false, connectionState: .disconnected, missingCredential: false,
                reachability: .online(route: "Tailscale")
            ),
            .online,
            "An online non-selected machine stays green even if the selected machine is disconnected"
        )
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: false, connectionState: .connected, missingCredential: false, reachability: .offline
            ),
            .offline
        )
        XCTAssertEqual(
            CantripServerDotState.resolve(
                isSelected: false, connectionState: .connected, missingCredential: true,
                reachability: .online(route: "Tailscale")
            ),
            .missingCredential
        )
        XCTAssertEqual(
            CantripServerDotState.accessibilityValue(
                isSelected: false, connectionState: .connected, connectionLabel: "Connected",
                missingCredential: false, reachability: .online(route: "Direct")
            ),
            "Online · Direct"
        )
        XCTAssertEqual(SettingsMacRow.Status.online("Direct").text, "Online · Direct")
        XCTAssertEqual(SettingsMacRow.Status.online(nil).text, "Online")
        XCTAssertEqual(SettingsMacRow.Status.online("Tailscale").color, .green)
        XCTAssertEqual(SettingsMacRow.Status.online("Tailscale").dotColor, CantripHomeTheme.connectedGreen)
    }

    func testRefreshServerReachabilityMarksOnlineHTTPSAndDirectTLSPSKServersGreen() async throws {
        let directToken = "macbook-direct-reachability-token"
        let directServer = try ReachabilityTLSServer(token: directToken)
        let directPort = try await directServer.start()
        defer { directServer.stop() }

        let wrongTokenServer = try ReachabilityTLSServer(token: "different-secret-on-host")
        let wrongPort = try await wrongTokenServer.start()
        defer { wrongTokenServer.stop() }

        let suite = "CantripServerReachabilityTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        var secrets: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { secrets[$0] },
            write: { secrets[$0] = $1 },
            remove: { secrets.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)

        let home = try profiles.add(ServerDraft(
            name: "Home", url: "https://home.tailnet.ts.net", credential: "tok-home", tailscaleOnly: true
        ))
        let macbook = try profiles.add(ServerDraft(
            name: "MacBook Pro", credential: directToken, directAddress: "127.0.0.1:\(directPort.rawValue)"
        ))
        let wrongTokenMac = try profiles.add(ServerDraft(
            name: "Rotated Mac", credential: "stale-client-token", directAddress: "127.0.0.1:\(wrongPort.rawValue)"
        ))
        let studio = try profiles.add(ServerDraft(
            name: "Studio", url: "https://studio.tailnet.ts.net", credential: "tok-studio", tailscaleOnly: true
        ))
        let offlineMac = try profiles.add(ServerDraft(
            name: "Offline Mac", url: "https://offline.tailnet.ts.net", credential: "tok-offline", tailscaleOnly: true
        ))
        let missingTokenMac = try profiles.add(ServerDraft(
            name: "Restored Mac", url: "https://restored.tailnet.ts.net", credential: "tok-temp", tailscaleOnly: true
        ))
        // Simulate a restored device where the saved entry has no Keychain credential.
        secrets.removeValue(forKey: "cantrip.server.\(missingTokenMac.id.uuidString).credential")
        try profiles.select(home)

        ReachabilityURLProtocol.handler = { request in
            switch request.url?.host {
            case "studio.tailnet.ts.net":
                XCTAssertEqual(request.url?.path, "/health")
                return (200, Data(#"{"status":"ok"}"#.utf8))
            case "offline.tailnet.ts.net":
                return (502, Data("bad gateway".utf8))
            default:
                throw URLError(.cannotConnectToHost)
            }
        }

        let remote = CantripRemoteModel(urlSession: makeSession(), servers: profiles)
        remote.connectionState = .connected
        profiles.refreshCredentialStatus()
        await remote.refreshServerReachability(force: true)

        XCTAssertEqual(remote.dotState(for: home), .online)
        XCTAssertEqual(remote.serverReachability[macbook.id], .online(route: "Direct"))
        XCTAssertEqual(remote.dotState(for: macbook), .online)
        XCTAssertTrue(remote.isServerOnline(macbook.id))

        XCTAssertEqual(remote.serverReachability[studio.id], .online(route: "Tailscale"))
        XCTAssertEqual(remote.dotState(for: studio), .online)
        XCTAssertTrue(remote.isServerOnline(studio.id))

        XCTAssertEqual(remote.serverReachability[wrongTokenMac.id], .offline)
        XCTAssertEqual(remote.dotState(for: wrongTokenMac), .offline)
        XCTAssertFalse(remote.isServerOnline(wrongTokenMac.id))

        XCTAssertEqual(remote.serverReachability[offlineMac.id], .offline)
        XCTAssertEqual(remote.dotState(for: offlineMac), .offline)
        XCTAssertFalse(remote.isServerOnline(offlineMac.id))

        XCTAssertNil(remote.serverReachability[missingTokenMac.id])
        XCTAssertEqual(remote.dotState(for: missingTokenMac), .missingCredential)
        XCTAssertFalse(remote.isServerOnline(missingTokenMac.id))
    }

    func testReachabilityRacesRoutesAndPreservesPreviousOnlineServerWhenSwitching() async throws {
        let directToken = "race-direct-token"
        let directServer = try ReachabilityTLSServer(token: directToken)
        let directPort = try await directServer.start()
        defer { directServer.stop() }

        let suite = "CantripServerReachabilityRace.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }

        var secrets: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { secrets[$0] },
            write: { secrets[$0] = $1 },
            remove: { secrets.removeValue(forKey: $0) }
        )
        let profiles = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let primary = try profiles.add(ServerDraft(
            name: "Home", url: "https://home.tailnet.ts.net", credential: "tok-home", tailscaleOnly: true
        ))
        let dualRoute = try profiles.add(ServerDraft(
            name: "MacBook", url: "https://down-tailscale.tailnet.ts.net", credential: directToken,
            tailscaleOnly: true, directAddress: "127.0.0.1:\(directPort.rawValue)"
        ))
        try profiles.select(primary)

        ReachabilityURLProtocol.handler = { request in
            if request.url?.host == "down-tailscale.tailnet.ts.net" {
                throw URLError(.cannotConnectToHost)
            }
            return (200, Data(#"{"status":"ok"}"#.utf8))
        }

        let remote = CantripRemoteModel(urlSession: makeSession(), servers: profiles)
        remote.connectionState = .connected
        await remote.refreshServerReachability(force: true)
        XCTAssertEqual(
            remote.serverReachability[dualRoute.id], .online(route: "Direct"),
            "Direct TLS-PSK route marks server online even when its Tailscale URL is unreachable"
        )

        // Switching away from a connected primary keeps it immediately green while the new server connects.
        try await remote.selectServer(dualRoute)
        XCTAssertEqual(remote.selectedServerID, dualRoute.id)
        XCTAssertNil(remote.serverReachability[dualRoute.id])
        XCTAssertTrue(remote.serverReachability[primary.id]?.isOnline == true)
        XCTAssertEqual(remote.dotState(for: primary), .online)
    }
}
