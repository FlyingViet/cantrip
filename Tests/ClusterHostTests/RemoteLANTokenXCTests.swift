import Network
import XCTest
@testable import Cantrip

/// The encrypted LAN port after the pairing token was replaced.
@MainActor
final class RemoteLANTokenXCTests: XCTestCase {
    @MainActor private final class Port { var port: Int? }

    /// The status of `GET /api/v1/ready`, or "refused" when the TLS connection doesn't open.
    static func ready(_ parameters: NWParameters, port: Int, bearer: String) async -> String {
        let connection = NWConnection(host: "127.0.0.1", port: NWEndpoint.Port(rawValue: UInt16(port))!, using: parameters)
        let queue = DispatchQueue(label: "lan-client-keys")
        return await withCheckedContinuation { done in
            var answered = false
            func finish(_ text: String) {
                guard !answered else { return }
                answered = true
                connection.cancel()
                done.resume(returning: text)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: Data("GET /api/v1/ready HTTP/1.1\r\nHost: x\r\nAuthorization: Bearer \(bearer)\r\nConnection: close\r\n\r\n".utf8), completion: .idempotent)
                    connection.receive(minimumIncompleteLength: 12, maximumLength: 4_096) { data, _, _, _ in
                        finish(String(decoding: (data ?? Data()).dropFirst(9).prefix(3), as: UTF8.self))
                    }
                case .failed, .waiting: finish("refused")
                default: break
                }
            }
            connection.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 5) { finish("timed out") } // check:allow-timer: a refused handshake may say nothing
        }
    }

    /// After the pairing token was replaced while Remote Control runs, the LAN port took the old one's key until a restart.
    func testTheLANPortTakesTheNewPairingTokenAndNotTheOld() async throws {
        let manager = SessionManager(), server = RemoteControlServer(manager: manager), port = Int.random(in: 43_100...48_000)
        server.advertisesLANService = false
        defer { withExtendedLifetime(manager) { server.stop() } } // the server holds it weakly
        let lan = Port()
        server.onLANStatus = { status in let port = status?.port; DispatchQueue.main.async { MainActor.assumeIsolated { lan.port = port } } }
        func opened() async throws -> Int {
            for _ in 0..<500 where lan.port == nil { try await Task.sleep(for: .milliseconds(10)) } // check:allow-timer: the port opens
            return try XCTUnwrap(lan.port)
        }
        server.start(port: port, token: "token-1")
        let first = try await opened()
        var got = await Self.ready(RemoteLANProtocol.parameters(token: "token-1"), port: first, bearer: "token-1")
        XCTAssertEqual(got, "200")
        server.revokeTokenImmediately(newToken: "token-2")
        await Task.yield()
        lan.port = nil
        server.start(port: port, token: "token-2") // As the app does when the token changed.
        let second = try await opened()
        XCTAssertEqual(second, first, "clients know this port")
        got = await Self.ready(RemoteLANProtocol.parameters(token: "token-2"), port: second, bearer: "token-2")
        XCTAssertEqual(got, "200")
        got = await Self.ready(RemoteLANProtocol.parameters(token: "token-1"), port: second, bearer: "token-1")
        XCTAssertNotEqual(got, "200")
        XCTAssertNotEqual(got, "401", "the old key doesn't even open the connection")
    }
}
