import ImageIO
import SwiftUI
import XCTest
@testable import Hermes

private final class AgentWindowsProtocol: URLProtocol {
    @MainActor static var handler: ((URLRequest) async throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        Task { @MainActor in
            do {
                let (status, data) = try await XCTUnwrap(Self.handler)(request)
                let response = try XCTUnwrap(HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil))
                client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: data)
                client?.urlProtocolDidFinishLoading(self)
            } catch { client?.urlProtocol(self, didFailWithError: error) }
        }
    }
}

/// The Background Windows screen: what it reads, that Stop is never undone by a slower read, and its words.
@MainActor
final class CantripAgentWindowsTests: XCTestCase {
    private let first = "11111111-1111-4111-8111-111111111111", second = "22222222-2222-4222-8222-222222222222"
    private var requests: [String] = []

    private func remote() async throws -> CantripRemoteModel {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [AgentWindowsProtocol.self]
        let client = URLSession(configuration: config)
        AgentWindowsProtocol.handler = { _ in (200, Data("{}".utf8)) }
        let remote = CantripRemoteModel(urlSession: client, authorizeSensitiveAction: { _ in XCTFail("Watching needs no Touch ID") })
        let configured = await remote.configure(url: "https://agent-windows.example", pairingToken: "fixture", tailscaleOnly: true)
        XCTAssertTrue(configured, remote.errorMessage ?? "")
        addTeardownBlock { @MainActor in
            remote.setAppActive(false); remote.clearConfiguration(); client.invalidateAndCancel()
            AgentWindowsProtocol.handler = nil
        }
        return remote
    }

    private func status(_ ids: [String], enabled: Bool = true, problem: String? = nil) -> Data {
        let windows = ids.map { id in
            #"{"id":"\#(id)","app":"Notes","title":"Packing list","tabID":"33333333-3333-4333-8333-333333333333","tab":"Trip","activity":"Reading the window","waiting":false,"shared":false,"openedAt":1,"lastUsedAt":2}"#
        }.joined(separator: ",")
        return Data(#"{"enabled":\#(enabled),"windows":[\#(windows)]\#(problem.map { #","problem":"\#($0)""# } ?? "")}"#.utf8)
    }

    private var picture: Data {
        let context = CGContext(data: nil, width: 6, height: 4, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let data = NSMutableData()
        let file = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil)!
        CGImageDestinationAddImage(file, context.makeImage()!, nil)
        CGImageDestinationFinalize(file)
        return Data(#"{"jpeg":"\#((data as Data).base64EncodedString())","width":6,"height":4}"#.utf8)
    }

    private func serve(_ answer: @escaping (String) async throws -> (Int, Data)) {
        requests = []
        AgentWindowsProtocol.handler = { request in
            let path = request.url?.path ?? ""
            guard path.contains("/agent-windows") else { return (200, Data("{}".utf8)) }
            self.requests.append("\(request.httpMethod ?? "GET") \(path)")
            return try await answer(path)
        }
    }

    func testItShowsEveryWindowLiveAndOnlyTheFocusedOnesPicture() async throws {
        let remote = try await remote(), model = CantripAgentWindowsModel(remote: remote)
        serve { $0.hasSuffix("/picture") ? (200, self.picture) : (200, self.status([self.first, self.second])) }
        await model.refresh()
        XCTAssertEqual(model.windows.map(\.name), ["Notes — Packing list", "Notes — Packing list"])
        XCTAssertEqual(model.images.count, 2)
        XCTAssertEqual(remote.agentWindowCount, 2)
        model.focused = UUID(uuidString: second)
        serve { $0.hasSuffix("/picture") ? (200, self.picture) : (200, self.status([self.first, self.second])) }
        await model.refresh()
        XCTAssertEqual(requests.filter { $0.hasSuffix("/picture") }, ["GET /api/v1/agent-windows/\(second)/picture"])
    }

    func testAMissingPictureKeepsTheLastOneAndSaysWhy() async throws {
        let model = CantripAgentWindowsModel(remote: try await remote())
        serve { $0.hasSuffix("/picture") ? (200, self.picture) : (200, self.status([self.first])) }
        await model.refresh()
        serve { $0.hasSuffix("/picture") ? (409, Data(#"{"error":"This window has no picture right now."}"#.utf8)) : (200, self.status([self.first])) }
        await model.refresh()
        let id = try XCTUnwrap(UUID(uuidString: first))
        XCTAssertNotNil(model.images[id])
        XCTAssertTrue(model.pictureProblems[id]?.contains("no picture") == true, "\(model.pictureProblems)")
    }

    /// The list was read just before Stop and arrives after it: the stopped window must not come back.
    func testASlowReadNeverBringsAStoppedWindowBack() async throws {
        let model = CantripAgentWindowsModel(remote: try await remote())
        serve { $0.hasSuffix("/picture") ? (200, self.picture) : (200, self.status([self.first])) }
        await model.refresh()
        let window = try XCTUnwrap(model.windows.first)
        var release: CheckedContinuation<Void, Never>?
        serve { path in
            if path.hasSuffix("/stop") { return (200, self.status([])) }
            await withCheckedContinuation { release = $0 }
            return (200, self.status([self.first]))
        }
        let reading = Task { await model.refresh() }
        while release == nil { await Task.yield() }
        await model.stop(window)
        XCTAssertTrue(model.windows.isEmpty, "Stop doesn't wait for the read")
        release?.resume()
        await reading.value
        XCTAssertTrue(model.windows.isEmpty && model.images.isEmpty)
        XCTAssertTrue(requests.contains("POST /api/v1/agent-windows/\(first)/stop"))
    }

    func testALockedMacShowsWhyAndAsksForNoPictures() async throws {
        let model = CantripAgentWindowsModel(remote: try await remote())
        serve { _ in (200, self.status([self.first], problem: "The Mac is locked.")) }
        await model.refresh()
        XCTAssertEqual(model.status?.problem, "The Mac is locked.")
        XCTAssertEqual(requests, ["GET /api/v1/agent-windows"])
    }

    func testAnOlderMacSaysToUpdate() async throws {
        let model = CantripAgentWindowsModel(remote: try await remote())
        serve { _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        await model.refresh()
        XCTAssertTrue(model.error?.contains("Update and reopen Cantrip on the Mac") == true, model.error ?? "no error")
    }

    func testTheCountComesWithTheTabList() throws {
        func count(_ json: String) throws -> Int? { try JSONDecoder().decode(CantripSessionsResponse.self, from: Data(json.utf8)).agentWindows }
        XCTAssertEqual(try count(#"{"sessions":[],"agentWindows":2}"#), 2)
        XCTAssertNil(try count(#"{"sessions":[]}"#))
        XCTAssertEqual(CantripAgentWindowsStrip.label(1), "1 background window")
        XCTAssertEqual(CantripAgentWindowsStrip.label(3), "3 background windows")
    }
}
