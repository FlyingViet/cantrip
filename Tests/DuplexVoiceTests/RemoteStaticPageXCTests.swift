import XCTest
@testable import Cantrip

/// The browser client's page (about 770 KB) was copied into new bytes on the main thread and
/// compressed again for every `GET /`, and carried no entity tag.
final class RemoteStaticPageXCTests: XCTestCase {
    func testAPageIsMadeWithItsCompressedBytesAndTag() throws {
        let html = String(repeating: "<p>The same line of a page, many times over.</p>\n", count: 600)
        let page = RemoteStaticPage(html: html)

        XCTAssertEqual(page.body, Data(html.utf8))
        XCTAssertEqual(page.entityTag, HTTPEntityTag.tag(for: Data(html.utf8)))
        let gzipped = try XCTUnwrap(page.gzipped)
        XCTAssertEqual(gzipped, HTTPCompression.gzip(Data(html.utf8)))
        XCTAssertLessThan(gzipped.count, page.body.count)

        // Too small to be worth compressing: sent as it is, as before.
        XCTAssertNil(RemoteStaticPage(html: "<p>short</p>").gzipped)
    }

    @MainActor
    func testTheServerAnswersWithThePreparedPageAndHonoursItsTag() async throws {
        let manager = SessionManager()
        let server = RemoteControlServer(manager: manager, sseBroker: RemoteSSEBroker())
        server.advertisesLANService = false
        let port = Int.random(in: 22_000...44_000)
        server.start(port: port, token: UUID().uuidString, servesLAN: false)
        defer {
            server.stop()
            _ = manager
        }
        for _ in 0..<250 where !server.isHTTPListenerReady { try await Task.sleep(for: .milliseconds(20)) }
        XCTAssertTrue(server.isHTTPListenerReady)

        func get(_ path: String, holding tag: String? = nil, encoding: String? = nil) async throws -> (response: HTTPURLResponse, body: Data) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            request.cachePolicy = .reloadIgnoringLocalCacheData
            request.timeoutInterval = 10
            if let tag { request.setValue(tag, forHTTPHeaderField: "If-None-Match") }
            if let encoding { request.setValue(encoding, forHTTPHeaderField: "Accept-Encoding") }
            let (data, response) = try await URLSession.shared.data(for: request)
            return (try XCTUnwrap(response as? HTTPURLResponse), data)
        }

        for (path, page, html) in [
            ("/", RemoteStaticPage.webApp, RemoteControlServer.webApp),
            ("/familiar", RemoteStaticPage.familiar, RemoteControlServer.familiarWebApp),
        ] {
            let first = try await get(path)
            XCTAssertEqual(first.response.statusCode, 200, path)
            XCTAssertEqual(first.body, Data(html.utf8), "\(path) isn't the page it was")
            XCTAssertEqual(first.response.value(forHTTPHeaderField: "Content-Type"), "text/html; charset=utf-8")
            XCTAssertEqual(first.response.value(forHTTPHeaderField: "Cache-Control"), "no-store")
            let tag = try XCTUnwrap(first.response.value(forHTTPHeaderField: "ETag"), "\(path) has no entity tag")
            XCTAssertEqual(tag, page.entityTag)

            // A client that holds this page gets no body.
            let held = try await get(path, holding: tag)
            XCTAssertEqual(held.response.statusCode, 304, path)
            XCTAssertTrue(held.body.isEmpty)
            XCTAssertEqual(held.response.value(forHTTPHeaderField: "ETag"), tag)

            // Another tag, or a client that can't take gzip, gets the whole page.
            let stale = try await get(path, holding: "W/\"0123456789abcdef0123456789abcdef\"")
            XCTAssertEqual(stale.response.statusCode, 200, path)
            XCTAssertEqual(stale.body, Data(html.utf8))
            let plain = try await get(path, encoding: "identity")
            XCTAssertEqual(plain.response.statusCode, 200, path)
            XCTAssertEqual(plain.body, Data(html.utf8))
            XCTAssertEqual(plain.response.value(forHTTPHeaderField: "ETag"), tag)
        }

        // Each page was made once, however often it is asked for.
        let built = RemoteStaticPage.built
        for _ in 0..<12 { _ = try await get("/") }
        XCTAssertEqual(RemoteStaticPage.built, built)
    }

    /// What every `GET /` used to cost: the page's bytes copied on the main thread, then
    /// compressed. Printed for the record; nothing is asserted about the time.
    func testWhatOneRequestUsedToCost() {
        let html = RemoteControlServer.webApp
        let clock = ContinuousClock()
        var copied = Data()
        let copy = clock.measure { for _ in 0..<20 { copied = Data(html.utf8) } }
        var gzipped: Data?
        let gzip = clock.measure { for _ in 0..<20 { gzipped = HTTPCompression.gzip(copied) } }
        func ms(_ duration: Duration) -> Double {
            Double(duration.components.seconds) * 1000 + Double(duration.components.attoseconds) / 1e15
        }
        print(String(
            format: "static-page: %d bytes, gzip %d bytes, copy %.2f ms, gzip %.2f ms per request",
            copied.count, gzipped?.count ?? 0, ms(copy) / 20, ms(gzip) / 20
        ))
        XCTAssertFalse(copied.isEmpty)
    }
}
