import AVFoundation
import CryptoKit
import XCTest
@testable import CantripWatch

final class CantripDeviceSignatureTests: XCTestCase {
    func testCanonicalStringMatchesContractVector() {
        let body = Data(#"{"text":"hi"}"#.utf8)
        let digest = SHA256.hash(data: body).map { String(format: "%02x", $0) }.joined()
        let expected = """
        cantrip-device-v1
        POST
        /api/v1/voice/turns
        1793580000
        bm9uY2Utbm9uY2UtMTY
        \(digest)
        """
        let canonical = CantripDeviceSignature.canonicalString(
            method: "POST", target: "/api/v1/voice/turns", time: "1793580000",
            nonce: "bm9uY2Utbm9uY2UtMTY", body: body
        )
        XCTAssertEqual(canonical, expected)
        XCTAssertFalse(canonical.hasSuffix("\n"))
        XCTAssertEqual(CantripDeviceSignature.bodyDigest(body), digest)
    }

    func testEmptyBodyDigest() {
        XCTAssertEqual(
            CantripDeviceSignature.bodyDigest(Data()),
            "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855"
        )
    }

    func testMethodIsUppercasedAndQueryIsSigned() {
        let canonical = CantripDeviceSignature.canonicalString(
            method: "get", target: "/api/v1/voice/turns/ABC?wait=20", time: "1", nonce: "n", body: Data()
        )
        XCTAssertEqual(canonical.components(separatedBy: "\n")[1], "GET")
        XCTAssertEqual(canonical.components(separatedBy: "\n")[2], "/api/v1/voice/turns/ABC?wait=20")
    }

    func testHeadersSignAndVerifyWithSoftwareKey() throws {
        let key = P256.Signing.PrivateKey()
        let signer = SoftwareDeviceSigner(key: key)
        let body = Data(#"{"text":"hi"}"#.utf8)
        let date = Date(timeIntervalSince1970: 1_793_580_000.7)
        let headers = try CantripDeviceSignature.headers(
            deviceID: "6F1C2A4E-0000-4000-8000-000000000001", method: "POST", target: "/api/v1/voice/turns",
            body: body, date: date, nonce: "bm9uY2Utbm9uY2UtMTY", sign: { try signer.signature(for: $0) }
        )
        XCTAssertEqual(headers["X-Cantrip-Device"], "6F1C2A4E-0000-4000-8000-000000000001")
        XCTAssertEqual(headers["X-Cantrip-Time"], "1793580000")
        XCTAssertEqual(headers["X-Cantrip-Nonce"], "bm9uY2Utbm9uY2UtMTY")

        let signatureData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(headers["X-Cantrip-Signature"])))
        let signature = try P256.Signing.ECDSASignature(derRepresentation: signatureData)
        let message = CantripDeviceSignature.canonicalString(
            method: "POST", target: "/api/v1/voice/turns", time: "1793580000",
            nonce: "bm9uY2Utbm9uY2UtMTY", body: body
        )
        let publicKey = try P256.Signing.PublicKey(x963Representation: signer.publicKeyX963)
        XCTAssertTrue(publicKey.isValidSignature(signature, for: Data(message.utf8)))
        XCTAssertFalse(publicKey.isValidSignature(signature, for: Data((message + "x").utf8)))
    }

    func testPublicKeyIsUncompressedX963Base64() throws {
        let signer = SoftwareDeviceSigner(key: P256.Signing.PrivateKey())
        let decoded = try XCTUnwrap(Data(base64Encoded: signer.publicKeyBase64))
        XCTAssertEqual(decoded.count, 65)
        XCTAssertEqual(decoded.first, 0x04)
    }

    func testNonceIsUnpaddedBase64URLOfAtLeast16Bytes() {
        let nonce = CantripDeviceSignature.makeNonce()
        XCTAssertNil(nonce.rangeOfCharacter(from: CharacterSet(charactersIn: "+/=")))
        let standard = nonce.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padded = standard + String(repeating: "=", count: (4 - standard.count % 4) % 4)
        XCTAssertGreaterThanOrEqual(Data(base64Encoded: padded)?.count ?? 0, 16)
        XCTAssertNotEqual(nonce, CantripDeviceSignature.makeNonce())
    }
}

final class CantripWatchProtocolTests: XCTestCase {
    func testTurnDecodesContractShape() throws {
        let json = Data("""
        {"turn": {"id": "0B8E6E3C-7A51-4C11-9A55-6B1F3B2C9D10", "status": "done",
         "transcript": "what's on my calendar", "reply": "**Two** meetings", "spoken": "Two meetings",
         "createdAt": "2026-11-01T19:00:00Z"}}
        """.utf8)
        let turn = try JSONDecoder().decode(CantripVoiceTurnEnvelope.self, from: json).turn
        XCTAssertEqual(turn.status, .done)
        XCTAssertTrue(turn.isFinished)
        XCTAssertEqual(turn.transcript, "what's on my calendar")
        XCTAssertEqual(turn.speakableText, "Two meetings")
    }

    func testUnknownStatusKeepsPollingAndReplyIsSpokenWithoutMarkdown() throws {
        let json = Data(#"{"turn": {"id": "A", "status": "transcribing", "reply": "**Hi** there"}}"#.utf8)
        let turn = try JSONDecoder().decode(CantripVoiceTurnEnvelope.self, from: json).turn
        XCTAssertEqual(turn.status, .thinking)
        XCTAssertFalse(turn.isFinished)
        XCTAssertEqual(turn.speakableText, "Hi there")
    }

    func testConfigDecodes() throws {
        let config = try JSONDecoder().decode(
            CantripVoiceConfig.self,
            from: Data(#"{"home": {"available": true}, "internet": "https://mac.example.ts.net:10000"}"#.utf8)
        )
        XCTAssertEqual(config.home?.available, true)
        XCTAssertEqual(CantripWatchURL.origin(config.internet)?.absoluteString, "https://mac.example.ts.net:10000")
        let off = try JSONDecoder().decode(CantripVoiceConfig.self, from: Data(#"{"home": {"available": false}, "internet": null}"#.utf8))
        XCTAssertNil(off.internet)
    }

    func testHTTPErrorsInPlainWords() {
        XCTAssertEqual(CantripWatchError.http(401, body: Data()), .unauthorized)
        XCTAssertEqual(CantripWatchError.http(422, body: Data(#"{"error": "Cantrip didn't catch that."}"#.utf8)), .noSpeech)
        XCTAssertEqual(CantripWatchError.http(503, body: Data()), .homeOff)
        XCTAssertEqual(CantripWatchError.http(500, body: Data(#"{"error": "Busy"}"#.utf8)).errorDescription, "Busy")
        XCTAssertEqual(CantripWatchError.noSpeech.errorDescription, "Didn't catch that. Try again.")
        XCTAssertEqual(CantripWatchError.unauthorized.errorDescription,
                       "This watch isn't set up anymore. Set it up again with your iPhone.")
        XCTAssertEqual(CantripWatchError.unreachable.errorDescription,
                       "Can't reach your Mac. Keep your iPhone nearby, or turn on the internet route in Cantrip on the Mac.")
    }

    func testRouteOrderPrefersTailnetThenLastWorking() throws {
        let tailnet = try XCTUnwrap(URL(string: "https://mac.example.ts.net"))
        let internet = try XCTUnwrap(URL(string: "https://mac.example.ts.net:10000"))
        XCTAssertEqual(CantripWatchRoute.order(tailnet: tailnet, internet: internet, lastWorking: nil).map(\.0),
                       [.tailnet, .internet])
        XCTAssertEqual(CantripWatchRoute.order(tailnet: tailnet, internet: internet, lastWorking: .internet).map(\.0),
                       [.internet, .tailnet])
        XCTAssertEqual(CantripWatchRoute.order(tailnet: tailnet, internet: nil, lastWorking: .internet).map(\.0),
                       [.tailnet])
    }

    func testURLsKeepTheSignedTargetExactly() throws {
        let base = try XCTUnwrap(CantripWatchURL.origin("https://Mac.Example.ts.net/"))
        XCTAssertEqual(base.absoluteString, "https://mac.example.ts.net")
        let target = try XCTUnwrap(CantripWatchURL.turnTarget(id: "0B8E6E3C-7A51-4C11-9A55-6B1F3B2C9D10", wait: 20))
        XCTAssertEqual(target, "/api/v1/voice/turns/0B8E6E3C-7A51-4C11-9A55-6B1F3B2C9D10?wait=20")
        XCTAssertEqual(CantripWatchURL.url(base: base, target: target)?.absoluteString, "https://mac.example.ts.net" + target)
        XCTAssertEqual(CantripWatchURL.turnTarget(id: "A", wait: 90), "/api/v1/voice/turns/A?wait=25")
        XCTAssertNil(CantripWatchURL.turnTarget(id: "../devices", wait: 0))
        let internet = try XCTUnwrap(CantripWatchURL.origin("https://mac.example.ts.net:10000"))
        XCTAssertEqual(CantripWatchURL.url(base: internet, target: "/api/v1/voice/config")?.absoluteString,
                       "https://mac.example.ts.net:10000/api/v1/voice/config")
    }

    func testOnlyHTTPSOriginsExceptLoopbackInDebug() {
        XCTAssertNil(CantripWatchURL.origin("http://mac.example.ts.net"))
        XCTAssertNil(CantripWatchURL.origin("https://user:pass@mac.example.ts.net"))
        XCTAssertNil(CantripWatchURL.origin(""))
        #if DEBUG
        XCTAssertEqual(CantripWatchURL.origin("http://127.0.0.1:8080")?.absoluteString, "http://127.0.0.1:8080")
        #endif
    }

    func testPlainTextStripsMarkdown() {
        let markdown = """
        # Today
        You have **two** meetings and a [doc](https://example.com) to read.
        - Standup at `9:30`
        * Review at *noon*

        ```
        code
        ```
        """
        XCTAssertEqual(CantripWatchText.plain(markdown), """
        Today
        You have two meetings and a doc to read.
        • Standup at 9:30
        • Review at noon
        """ + "\n\n" + "code")
    }
}

final class CantripSilenceDetectorTests: XCTestCase {
    func testStopsAfterPauseFollowingSpeech() {
        var detector = CantripSilenceDetector()
        var time: TimeInterval = 0
        func feed(_ level: Float, for seconds: TimeInterval) -> CantripSilenceDetector.Decision {
            var decision = CantripSilenceDetector.Decision.keepRecording
            let end = time + seconds
            while time < end - 0.0001, decision == .keepRecording {
                time += 0.1
                decision = detector.add(level: level, at: time)
            }
            return decision
        }
        XCTAssertEqual(feed(-55, for: 0.5), .keepRecording)
        XCTAssertEqual(feed(-20, for: 2), .keepRecording)
        XCTAssertTrue(detector.speechStarted)
        XCTAssertEqual(feed(-55, for: 1.3), .keepRecording)
        XCTAssertEqual(feed(-55, for: 0.4), .speechEnded)
    }

    func testLoudSpeechCountsEvenWhenItStartsAtOnce() {
        var detector = CantripSilenceDetector()
        var decision = CantripSilenceDetector.Decision.keepRecording
        for step in 1...5 { decision = detector.add(level: -22, at: Double(step) * 0.1) }
        XCTAssertEqual(decision, .keepRecording)
        XCTAssertTrue(detector.speechStarted)
    }

    func testGivesUpWithoutSpeechAndCapsLength() {
        var quiet = CantripSilenceDetector()
        var decision = CantripSilenceDetector.Decision.keepRecording
        var time: TimeInterval = 0
        while decision == .keepRecording, time < 20 {
            time += 0.1
            decision = quiet.add(level: -50, at: time)
        }
        XCTAssertEqual(decision, .noSpeech)
        XCTAssertEqual(time, 10, accuracy: 0.11)

        var talker = CantripSilenceDetector()
        XCTAssertEqual(talker.add(level: -10, at: 60), .maxDuration)
    }
}

final class WatchPhoneLinkReplyTests: XCTestCase {
    func testRegistrationReplyBecomesConfiguration() throws {
        let configuration = try WatchPhoneLink.configuration(from: [
            "deviceID": "6F1C2A4E-0000-4000-8000-000000000001",
            "tailnet": "https://mac.example.ts.net",
            "internet": "https://mac.example.ts.net:10000",
            "server": "Studio Mac",
        ])
        XCTAssertEqual(configuration.deviceID, "6F1C2A4E-0000-4000-8000-000000000001")
        XCTAssertEqual(configuration.tailnet.absoluteString, "https://mac.example.ts.net")
        XCTAssertEqual(configuration.internet?.absoluteString, "https://mac.example.ts.net:10000")
        XCTAssertEqual(configuration.serverName, "Studio Mac")
    }

    func testRegistrationErrorIsShownAsIs() {
        XCTAssertThrowsError(try WatchPhoneLink.configuration(from: ["error": "Pair Cantrip first."])) { error in
            XCTAssertEqual((error as? CantripWatchError)?.errorDescription, "Pair Cantrip first.")
        }
        XCTAssertThrowsError(try WatchPhoneLink.configuration(from: ["deviceID": "X", "tailnet": "http://mac.example"]))
    }
}

/// Stands in for the Mac: records each request and answers with `handler`.
private final class StubMac: @unchecked Sendable {
    private let lock = NSLock()
    private var handler: (URLRequest, Data) throws -> (Int, Data)
    private var recorded: [(URLRequest, Data)] = []

    init(_ handler: @escaping (URLRequest, Data) throws -> (Int, Data)) {
        self.handler = handler
    }

    var requests: [(URLRequest, Data)] {
        lock.lock()
        defer { lock.unlock() }
        return recorded
    }

    func answer(_ request: URLRequest) throws -> (Data, URLResponse) {
        lock.lock()
        let body = request.httpBody ?? Data()
        recorded.append((request, body))
        let handler = handler
        lock.unlock()
        let (status, data) = try handler(request, body)
        let response = try XCTUnwrap(HTTPURLResponse(
            url: try XCTUnwrap(request.url), statusCode: status, httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        ))
        return (data, response)
    }
}

final class CantripWatchClientTests: XCTestCase {
    private let key = P256.Signing.PrivateKey()
    private let deviceID = "6F1C2A4E-0000-4000-8000-000000000001"

    override func setUp() {
        WatchSettings.lastRoute = nil
    }

    override func tearDown() {
        WatchSettings.lastRoute = nil
    }

    private func makeClient(_ mac: StubMac, internet: String? = nil) throws -> CantripWatchClient {
        CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: internet.flatMap(URL.init(string:)),
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { try mac.answer($0) }
        )
    }

    private func assertSigned(_ request: URLRequest, body: Data, file: StaticString = #filePath, line: UInt = #line) throws {
        let url = try XCTUnwrap(request.url)
        let target = url.path + (url.query.map { "?\($0)" } ?? "")
        XCTAssertEqual(request.value(forHTTPHeaderField: "X-Cantrip-Device"), deviceID, file: file, line: line)
        let time = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Cantrip-Time"))
        XCTAssertLessThan(abs(Double(try XCTUnwrap(Int(time))) - Date().timeIntervalSince1970), 5, file: file, line: line)
        let nonce = try XCTUnwrap(request.value(forHTTPHeaderField: "X-Cantrip-Nonce"))
        let signature = try P256.Signing.ECDSASignature(derRepresentation: try XCTUnwrap(
            Data(base64Encoded: try XCTUnwrap(request.value(forHTTPHeaderField: "X-Cantrip-Signature")))
        ))
        let message = CantripDeviceSignature.canonicalString(
            method: try XCTUnwrap(request.httpMethod), target: target, time: time, nonce: nonce, body: body
        )
        XCTAssertTrue(key.publicKey.isValidSignature(signature, for: Data(message.utf8)), file: file, line: line)
        XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"), file: file, line: line)
    }

    func testTextTurnIsSignedAndFollowedUntilDone() async throws {
        let mac = StubMac { request, body in
            switch (request.httpMethod, request.url?.path) {
            case ("GET", "/api/v1/voice/config"):
                return (200, Data(#"{"home": {"available": true}, "internet": "https://mac.example.ts.net:10000"}"#.utf8))
            case ("POST", "/api/v1/voice/turns"):
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                XCTAssertEqual(try JSONSerialization.jsonObject(with: body) as? [String: String], ["text": "what's next"])
                return (202, Data(#"{"turn": {"id": "T1", "status": "queued", "transcript": "what's next"}}"#.utf8))
            default:
                XCTAssertEqual(request.url?.query, "wait=20")
                return (200, Data(#"{"turn": {"id": "T1", "status": "done", "reply": "**Lunch**", "spoken": "Lunch"}}"#.utf8))
            }
        }
        let client = try makeClient(mac)
        let started = try await client.startTurn(text: "what's next")
        XCTAssertEqual(started.status, .queued)
        let final = try await client.follow(started, until: Date().addingTimeInterval(25))
        XCTAssertEqual(final.speakableText, "Lunch")
        XCTAssertEqual(mac.requests.map { $0.0.url?.path }, [
            "/api/v1/voice/config", "/api/v1/voice/turns", "/api/v1/voice/turns/T1",
        ])
        for (request, body) in mac.requests { try assertSigned(request, body: body) }
        XCTAssertEqual(WatchSettings.lastRoute, .tailnet)
    }

    func testFallsBackToTheInternetRouteAndRemembersIt() async throws {
        let mac = StubMac { request, _ in
            guard request.url?.port == 10000 else { throw URLError(.cannotConnectToHost) }
            if request.url?.path == "/api/v1/voice/config" {
                return (200, Data(#"{"home": {"available": true}, "internet": "https://mac.example.ts.net:10000"}"#.utf8))
            }
            return (202, Data(#"{"turn": {"id": "T2", "status": "thinking"}}"#.utf8))
        }
        let client = try makeClient(mac, internet: "https://mac.example.ts.net:10000")
        let audio = Data(repeating: 7, count: 1000)
        _ = try await client.startTurn(audio: audio)
        XCTAssertEqual(WatchSettings.lastRoute, .internet)
        let upload = try XCTUnwrap(mac.requests.last { $0.0.httpMethod == "POST" })
        XCTAssertEqual(upload.0.url?.absoluteString, "https://mac.example.ts.net:10000/api/v1/voice/turns")
        XCTAssertEqual(upload.0.value(forHTTPHeaderField: "Content-Type"), "audio/mp4")
        XCTAssertEqual(upload.1, audio)
        try assertSigned(upload.0, body: upload.1)
    }

    func testUnreachableMacAndHomeOffInPlainWords() async throws {
        let offline = StubMac { _, _ in throw URLError(.cannotConnectToHost) }
        do {
            _ = try await makeClient(offline).startTurn(text: "hi")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CantripWatchError, .unreachable)
        }

        let homeOff = StubMac { _, _ in (200, Data(#"{"home": {"available": false}, "internet": null}"#.utf8)) }
        do {
            _ = try await makeClient(homeOff).startTurn(text: "hi")
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CantripWatchError, .homeOff)
        }
        XCTAssertFalse(homeOff.requests.contains { $0.0.httpMethod == "POST" })
    }

    func testRejectedDeviceAndNoSpeech() async throws {
        let noSpeech = StubMac { request, _ in
            request.httpMethod == "GET" ? (200, Data(#"{"home": {"available": true}}"#.utf8))
                : (422, Data(#"{"error": "Cantrip didn't catch that."}"#.utf8))
        }
        do {
            _ = try await makeClient(noSpeech).startTurn(audio: Data([1, 2, 3]))
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CantripWatchError, .noSpeech)
        }
        let removed = StubMac { _, _ in (401, Data()) }
        do {
            _ = try await makeClient(removed).turn(id: "T1", wait: 0)
            XCTFail("expected an error")
        } catch {
            XCTAssertEqual(error as? CantripWatchError, .unauthorized)
        }
    }
}

@MainActor
final class TalkToCantripTests: XCTestCase {
    override func setUp() async throws {
        _ = WatchListenRequest.shared.take()
    }

    func testPerformLeavesOneListenRequestForTheApp() async throws {
        _ = try await TalkToCantripIntent().perform()
        XCTAssertTrue(WatchListenRequest.shared.pending)
        XCTAssertTrue(WatchListenRequest.shared.take())
        XCTAssertFalse(WatchListenRequest.shared.take(), "a request starts one turn")
        XCTAssertFalse(WatchListenRequest.shared.pending)
    }

    func testListenRequestStartsATurnOnlyWhenNoneIsUnderWay() {
        typealias Phase = WatchVoiceModel.Phase
        for phase in [Phase.ready, .failed("No connection"), .speaking] {
            XCTAssertTrue(phase.listenRequestStartsTurn, "\(phase)")
        }
        // A reply still coming keeps going however long Home takes.
        for phase in [Phase.listening, .sending, .thinking] {
            XCTAssertFalse(phase.listenRequestStartsTurn, "\(phase)")
        }
    }

    func testOpensTheAppAndHasNoShortAnswerWait() {
        XCTAssertEqual(TalkToCantripIntent.supportedModes, .foreground)
        XCTAssertGreaterThanOrEqual(WatchVoiceModel.answerLimit, 600)
    }

    func testTitleNamesNoAppleProduct() {
        let title = String(localized: TalkToCantripIntent.title)
        XCTAssertEqual(title, "Talk to Cantrip")
        for word in ["Mac", "iPhone", "Watch", "Siri", "Apple"] {
            XCTAssertFalse(title.contains(word), word)
        }
    }

    func testRequestWaitsForTheModelWhileTheAppIsInactive() {
        let model = WatchVoiceModel()
        WatchListenRequest.shared.request()
        model.consumeListenRequest()
        XCTAssertTrue(WatchListenRequest.shared.pending, "kept until the app is active")
        XCTAssertEqual(model.phase, .ready)
        _ = WatchListenRequest.shared.take()
    }
}

final class WatchDuplexVoiceTests: XCTestCase {
    private let key = P256.Signing.PrivateKey()
    private let deviceID = "6F1C2A4E-0000-4000-8000-000000000001"

    override func setUp() {
        WatchSettings.lastRoute = nil
    }

    override func tearDown() {
        WatchSettings.lastRoute = nil
    }

    func testSharedAudioPacketAndBargeInDetectorWorkOnWatch() {
        let pcm = Data((0..<DuplexVoiceAudioPacket.defaultPCM16FrameBytes).map { UInt8($0 & 0xFF) })
        let packet = DuplexVoiceAudioPacket(codec: .pcm16, sampleRate: 24_000, sequence: 12, payload: pcm)
        XCTAssertEqual(DuplexVoiceAudioPacket.decode(packet.encode()), packet)

        var detector = DuplexBargeInDetector(rmsThreshold: 0.05, requiredConsecutiveFrames: 3, cooldownFrames: 4)
        XCTAssertFalse(detector.evaluate(rms: 0.09, assistantSpeaking: true, muted: false))
        XCTAssertFalse(detector.evaluate(rms: 0.09, assistantSpeaking: true, muted: false))
        XCTAssertTrue(detector.evaluate(rms: 0.09, assistantSpeaking: true, muted: false))
        XCTAssertFalse(detector.evaluate(rms: 0.09, assistantSpeaking: true, muted: false))
    }

    func testSignedDuplexWebSocketRequestUsesWSSAndP256Signature() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: URL(string: "https://mac.example.ts.net:10000"),
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        // Tailnet route first by default -> wss://mac.example.ts.net/api/v1/voice/duplex
        let req = try await client.signedDuplexWebSocketRequest()
        XCTAssertEqual(req.url?.absoluteString, "wss://mac.example.ts.net/api/v1/voice/duplex")
        XCTAssertEqual(req.httpMethod, "GET")
        XCTAssertNil(req.value(forHTTPHeaderField: "Authorization"))
        XCTAssertEqual(req.value(forHTTPHeaderField: "X-Cantrip-Device"), deviceID)
        let time = try XCTUnwrap(req.value(forHTTPHeaderField: "X-Cantrip-Time"))
        let nonce = try XCTUnwrap(req.value(forHTTPHeaderField: "X-Cantrip-Nonce"))
        let sigData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(req.value(forHTTPHeaderField: "X-Cantrip-Signature"))))
        let sig = try P256.Signing.ECDSASignature(derRepresentation: sigData)
        let canonical = CantripDeviceSignature.canonicalString(
            method: "GET", target: "/api/v1/voice/duplex", time: time, nonce: nonce, body: Data()
        )
        XCTAssertTrue(key.publicKey.isValidSignature(sig, for: Data(canonical.utf8)))

        // When lastRoute is internet (LTE Funnel :10000), WebSocket uses wss://...:10000/api/v1/voice/duplex.
        WatchSettings.lastRoute = .internet
        let lteReq = try await client.signedDuplexWebSocketRequest()
        XCTAssertEqual(lteReq.url?.absoluteString, "wss://mac.example.ts.net:10000/api/v1/voice/duplex")
    }

    func testDuplexStatusDecodesAndHandles404Fallback() async throws {
        let onlineMac = StubMac { request, _ in
            XCTAssertEqual(request.url?.path, "/api/v1/voice/duplex/status")
            let body = Data(#"{"enabled":true,"configured":true,"reachable":true,"fallbackToOnDevice":false,"model":"moshi-mlx","protocolVersion":1,"activeSessions":0}"#.utf8)
            return (200, body)
        }
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { try onlineMac.answer($0) }
        )
        let status = try await client.duplexStatus(refresh: false)
        XCTAssertTrue(status.reachable)
        XCTAssertFalse(status.fallbackToOnDevice)
        XCTAssertEqual(status.model, "moshi-mlx")

        let oldMac = StubMac { _, _ in (404, Data(#"{"error":"not found"}"#.utf8)) }
        let oldClient = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { try oldMac.answer($0) }
        )
        let fallbackStatus = try await oldClient.duplexStatus(refresh: false)
        XCTAssertFalse(fallbackStatus.reachable)
        XCTAssertTrue(fallbackStatus.fallbackToOnDevice)
    }

    @MainActor
    func testWatchDuplexControllerFallsBackAutomaticallyWhenOffline() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.ts.net")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )
        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: false, fallbackToOnDevice: true, reason: "Studio offline")
        }
        var fallbackReason: String?
        let started = await controller.start(client: client) { reason in
            fallbackReason = reason
        }
        XCTAssertFalse(started)
        XCTAssertEqual(fallbackReason, "Studio offline")
        XCTAssertEqual(controller.mode, .fallback(reason: "Studio offline"))
    }

    @MainActor
    func testWatchDuplexControllerHandlesBargeInDelegationAndErrorFallback() {
        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true
        controller.handleControlEvent(.sessionReady(sessionID: "w1", model: "minicpm-o-4.5-mlx", sampleRate: 24_000, epoch: 0))
        XCTAssertEqual(controller.mode, .live(model: "minicpm-o-4.5-mlx"))

        controller.handleControlEvent(.assistantState(state: "speaking", epoch: 0))
        XCTAssertEqual(controller.assistantState, .speaking)
        controller.triggerBargeIn()
        XCTAssertEqual(controller.bargeInCount, 1)
        XCTAssertEqual(controller.assistantState, .listening)

        controller.handleControlEvent(.delegateRequest(callID: "c9", prompt: "Check bills", ackSpoken: "Checking bills…"))
        XCTAssertEqual(controller.activeDelegation?.callID, "c9")
        controller.handleControlEvent(.delegateResult(callID: "c9", ok: true, spoken: "All bills paid.", summary: "All paid", error: nil))
        XCTAssertNil(controller.activeDelegation)
        XCTAssertEqual(controller.assistantTranscript, "All bills paid.")

        // Displays are for screens that draw them: one that arrives here changes nothing.
        controller.handleControlEvent(.screen(json: #"{"type":"display.show","display":{"id":"a","kind":"steps"}}"#))
        XCTAssertEqual(controller.assistantTranscript, "All bills paid.")
        XCTAssertEqual(controller.assistantState, .listening)
        XCTAssertEqual(controller.mode, .live(model: "minicpm-o-4.5-mlx"))

        controller.handleControlEvent(.sessionError(code: "worker_offline", message: "Worker stopped", recoverable: false, fallbackToOnDevice: true))
        XCTAssertEqual(controller.mode, .fallback(reason: "Worker stopped"))
    }

    @MainActor
    func testWatchDuplexControllerIgnoresSilentFramesWhileListening() {
        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true
        controller.handleControlEvent(.sessionReady(sessionID: "w2", model: "moshika-mlx-q4", sampleRate: 24_000, epoch: 0))
        controller.handleControlEvent(.assistantState(state: "listening", epoch: 0))

        let silent = DuplexVoiceAudioPacket(
            codec: .pcm16,
            sampleRate: 24_000,
            sequence: 1,
            payload: Data(repeating: 0, count: DuplexVoiceAudioPacket.defaultPCM16FrameBytes)
        ).encode()
        controller.handleIncomingAudio(silent)
        XCTAssertEqual(controller.assistantState, .listening)
    }

    @MainActor
    func testWatchDuplexControllerDispatchesSurfaceEvents() {
        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true

        var receivedSurface: WatchSurface?
        var receivedState: (String, String, String?)?
        var removedID: String?
        controller.onSurfaceUpsert = { receivedSurface = $0 }
        controller.onSurfaceState = { receivedState = ($0, $1, $2) }
        controller.onSurfaceRemove = { id, _ in removedID = id }

        let surfaceJSON = #"{"type":"watch.surface","surface":{"version":1,"id":"input-123","kind":"approval","title":"Approve push","priority":100,"status":"active","blocks":[{"type":"approval","requestId":"123","detail":"git push origin main"}]}}"#
        let parsedUpsert = DuplexVoiceControlEvent.parse(surfaceJSON)
        XCTAssertNotNil(parsedUpsert)
        if let parsedUpsert { controller.handleControlEvent(parsedUpsert) }
        XCTAssertEqual(receivedSurface?.id, "input-123")
        XCTAssertEqual(receivedSurface?.kind, "approval")

        let stateJSON = #"{"type":"watch.surface.state","surfaceId":"input-123","status":"approved","detail":"Approved on Watch"}"#
        if let parsedState = DuplexVoiceControlEvent.parse(stateJSON) {
            controller.handleControlEvent(parsedState)
        }
        XCTAssertEqual(receivedState?.0, "input-123")
        XCTAssertEqual(receivedState?.1, "approved")

        let removeJSON = #"{"type":"watch.surface.remove","surfaceId":"input-123","reason":"dismissed"}"#
        if let parsedRemove = DuplexVoiceControlEvent.parse(removeJSON) {
            controller.handleControlEvent(parsedRemove)
        }
        XCTAssertEqual(removedID, "input-123")
    }

    @MainActor
    func testWatchDuplexExtendedRuntimeKeepAliveAndPeriodicPings() async throws {
        @MainActor
        final class FakeRuntimeKeeper: WatchExtendedRuntimeKeeping {
            var isActive = false
            var startCount = 0
            var stopCount = 0
            var invalidatedHandler: (@MainActor (String) -> Void)?

            func start(
                onStarted: @escaping @MainActor (Date?) -> Void,
                onWillExpire: @escaping @MainActor () -> Void,
                onInvalidated: @escaping @MainActor (String) -> Void
            ) {
                startCount += 1
                isActive = true
                invalidatedHandler = onInvalidated
                onStarted(Date().addingTimeInterval(3_600))
            }

            func stop() {
                stopCount += 1
                isActive = false
                invalidatedHandler = nil
            }
        }

        let keeper = FakeRuntimeKeeper()
        let controller = WatchDuplexController(runtimeKeeper: keeper)
        var appIsActive = true
        controller.applicationIsActiveProvider = { appIsActive }
        controller.runtimeSessionRearmCooldown = 0.0
        controller.skipAudioEngineForTests = true
        controller.keepaliveInterval = 0.04
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(
                enabled: true,
                configured: true,
                reachable: true,
                fallbackToOnDevice: false,
                workerURL: "wss://studio.example:8766",
                model: "Test Duplex",
                capabilities: nil,
                reason: nil
            )
        }
        controller.requestBuilder = {
            URLRequest(url: URL(string: "wss://mac.example/api/v1/voice/duplex")!)
        }
        controller.socketConnector = { _, _ in nil }
        controller.telemetryReporter = { _, _, _, _ in }

        var sentControls: [String] = []
        controller.controlMessageSink = { sentControls.append($0) }

        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        let started = await controller.start(client: client, onFallback: { _ in })
        XCTAssertTrue(started)
        XCTAssertEqual(keeper.startCount, 1, "WKExtendedRuntimeSession must start with live duplex")
        XCTAssertTrue(keeper.isActive)

        // Wait long enough for at least one periodic keepalive ping while thinking/listening.
        try await Task.sleep(for: .milliseconds(120))
        let pings = sentControls.filter { $0.contains(#""type":"ping""#) }
        XCTAssertGreaterThanOrEqual(pings.count, 1, "Periodic keepalive pings must flow while duplex is live")

        // Unexpected invalidation while inactive or with "must be active" must NOT spin-loop re-arm.
        appIsActive = false
        keeper.invalidatedHandler?("The app must be active and before applicationWillResignActive to start or schedule a WKExtendedRuntimeSession.")
        XCTAssertEqual(keeper.startCount, 1, "Must NOT spin-loop re-arming WKExtendedRuntimeSession while inactive")

        // Returning to active state cleanly re-arms WKExtendedRuntimeSession once.
        appIsActive = true
        controller.resumeAudioIfInterrupted()
        XCTAssertEqual(keeper.startCount, 2, "Returning active must re-arm WKExtendedRuntimeSession")

        // Invalidation while active (after cooldown) re-arms cleanly.
        keeper.invalidatedHandler?("expired")
        XCTAssertEqual(keeper.startCount, 3, "Must re-arm WKExtendedRuntimeSession if invalidated while active")

        // Stopping duplex invalidates the extended runtime session cleanly.
        controller.stop()
        XCTAssertFalse(keeper.isActive)
        XCTAssertGreaterThanOrEqual(keeper.stopCount, 1)
    }
}

final class WatchSurfaceAndMascotTests: XCTestCase {
    private let key = P256.Signing.PrivateKey()
    private let deviceID = "6F1C2A4E-0000-4000-8000-000000000001"

    override func setUp() {
        WatchSettings.lastRoute = nil
    }

    override func tearDown() {
        WatchSettings.lastRoute = nil
    }

    func testMascotMoodPrioritizesApprovalsAndReflectsPhases() {
        XCTAssertEqual(WatchMascotMood.resolve(phase: .ready, hasPendingApproval: false, isCelebrating: false), .idle)
        XCTAssertEqual(WatchMascotMood.resolve(phase: .listening, hasPendingApproval: false, isCelebrating: false), .listening)
        XCTAssertEqual(WatchMascotMood.resolve(phase: .thinking, hasPendingApproval: false, isCelebrating: false), .thinking)
        XCTAssertEqual(WatchMascotMood.resolve(phase: .speaking, hasPendingApproval: false, isCelebrating: false), .speaking)
        XCTAssertEqual(WatchMascotMood.resolve(phase: .failed("Oops"), hasPendingApproval: false, isCelebrating: false), .error)
        XCTAssertEqual(WatchMascotMood.resolve(phase: .ready, hasPendingApproval: false, isCelebrating: true), .celebrating)
        // Pending approval takes top priority so Pip visibly alerts the user.
        XCTAssertEqual(WatchMascotMood.resolve(phase: .listening, hasPendingApproval: true, isCelebrating: false), .waitingForApproval)
    }

    func testWatchSurfaceDecodesAllBlocksAndSurvivesUnknownFutureBlock() throws {
        let json = Data("""
        {
          "version": 1,
          "id": "home-space",
          "kind": "space",
          "title": "Smart Home",
          "symbol": "house.fill",
          "priority": 60,
          "status": "active",
          "state": {"lamp": true, "temp": 71},
          "blocks": [
            {"type": "stat", "stats": [{"label": "Indoor", "value": "71°F"}]},
            {"type": "toggle", "label": "Lamp", "stateKey": "lamp", "isOn": true, "actionId": "toggle-lamp"},
            {"type": "stepper", "label": "Thermostat", "stateKey": "temp", "numericValue": 71, "minValue": 60, "maxValue": 80, "step": 1, "unit": "°F", "actionId": "step-temp"},
            {"type": "checklist", "title": "Routine", "checklistItems": [{"id": "c1", "stateKey": "door", "label": "Lock door", "checked": false}]},
            {"type": "progress", "label": "Battery", "fraction": 0.85, "style": "circular", "valueText": "85%"},
            {"type": "futureWidgetV2", "title": "Graceful fallback text"}
          ]
        }
        """.utf8)
        let surface = try JSONDecoder().decode(WatchSurface.self, from: json)
        XCTAssertEqual(surface.id, "home-space")
        XCTAssertEqual(surface.blocks.count, 6)
        XCTAssertEqual(surface.boolState(for: "lamp", fallback: false), true)
        XCTAssertEqual(surface.numberState(for: "temp", fallback: 65), 71)
        XCTAssertEqual(surface.blocks.last?.type, "futureWidgetV2")
    }

    func testSignedInputAndSurfaceActionEndpoints() async throws {
        let mac = StubMac { request, body in
            let path = request.url?.path ?? ""
            if request.httpMethod == "GET", path == "/api/v1/voice/surfaces" {
                let payload = #"{"version":1,"pendingInputCount":1,"surfaces":[{"version":1,"id":"input-ABC","kind":"approval","title":"Run deploy","priority":100,"status":"active","blocks":[{"type":"approval","requestId":"ABC","detail":"make deploy"}]}]}"#
                return (200, Data(payload.utf8))
            }
            if request.httpMethod == "POST", path == "/api/v1/voice/inputs/ABC" {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                XCTAssertEqual(obj?["decision"] as? String, "approve")
                return (200, Data(#"{"accepted":true,"requestId":"ABC","status":"approved"}"#.utf8))
            }
            if request.httpMethod == "POST", path == "/api/v1/voice/surfaces/home-space/action" {
                let obj = try JSONSerialization.jsonObject(with: body) as? [String: Any]
                XCTAssertEqual(obj?["actionId"] as? String, "toggle-lamp")
                XCTAssertEqual(obj?["value"] as? Bool, true)
                return (200, Data(#"{"ok":true,"status":"updated","message":"Lamp on"}"#.utf8))
            }
            return (404, Data())
        }

        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: URL(string: "https://mac.example.test:10000"),
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { try mac.answer($0) }
        )

        let fetched = try await client.fetchSurfaces()
        XCTAssertEqual(fetched.pendingInputCount, 1)
        XCTAssertEqual(fetched.surfaces.first?.id, "input-ABC")

        let approved = try await client.respondToInput(requestID: "ABC", decision: "approve")
        XCTAssertTrue(approved.accepted)
        XCTAssertEqual(approved.status, "approved")

        let action = try await client.invokeSurfaceAction(
            surfaceID: "home-space", actionID: "toggle-lamp", stateKey: "lamp", value: .bool(true)
        )
        XCTAssertTrue(action.ok)
        XCTAssertEqual(action.message, "Lamp on")

        // Every request must carry valid P-256 device signature headers and never a Bearer token.
        for (request, _) in mac.requests {
            XCTAssertEqual(request.value(forHTTPHeaderField: "X-Cantrip-Device"), deviceID)
            XCTAssertNotNil(request.value(forHTTPHeaderField: "X-Cantrip-Signature"))
            XCTAssertNil(request.value(forHTTPHeaderField: "Authorization"))
        }
    }

    @MainActor
    func testVoiceModelApprovalLocksAfterConflictAndRollsBackFailedToggle() async throws {
        let mac = StubMac { request, _ in
            if request.url?.path == "/api/v1/voice/inputs/REQ-1" {
                return (409, Data(#"{"error":"Already answered on iPhone."}"#.utf8))
            }
            if request.url?.path == "/api/v1/voice/surfaces/space-1/action" {
                return (500, Data(#"{"error":"Device offline"}"#.utf8))
            }
            return (200, Data(#"{"version":1,"pendingInputCount":0,"surfaces":[]}"#.utf8))
        }
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { try mac.answer($0) }
        )

        let model = WatchVoiceModel()
        model.setClientForTests(client)

        var approvalBlock = WatchSurface.Block(type: "approval")
        approvalBlock.requestId = "REQ-1"
        let approvalSurface = WatchSurface(
            id: "input-REQ-1", kind: "approval", title: "Approve?", priority: 100, status: "active", blocks: [approvalBlock]
        )
        model.upsertSurface(approvalSurface)
        XCTAssertEqual(model.mascotMood, .waitingForApproval)

        model.approveInput(requestID: "REQ-1")
        try await Task.sleep(nanoseconds: 150_000_000)
        XCTAssertEqual(model.surfaces.first?.status, "expired")
        XCTAssertFalse(model.hasPendingApproval)

        var toggleBlock = WatchSurface.Block(type: "toggle")
        toggleBlock.stateKey = "lamp"
        toggleBlock.isOn = false
        toggleBlock.actionId = "toggle-lamp"
        let spaceSurface = WatchSurface(
            id: "space-1", kind: "space", title: "Lights", priority: 50, status: "active",
            blocks: [toggleBlock], state: ["lamp": .bool(false)]
        )
        model.upsertSurface(spaceSurface)
        model.toggleControl(surfaceID: "space-1", actionID: "toggle-lamp", stateKey: "lamp", isOn: true)
        try await Task.sleep(nanoseconds: 150_000_000)
        // Failed server call rolls the toggle back to false.
        let updated = model.surfaces.first(where: { $0.id == "space-1" })
        XCTAssertEqual(updated?.boolState(for: "lamp", fallback: true), false)
    }

    func testSignedDuplexWebSocketRequestsSetAVStreamingAndOrderBothRoutes() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: URL(string: "https://mac.example.test:10000"),
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        let requests = try await client.signedDuplexWebSocketRequests()
        XCTAssertEqual(requests.map(\.route), [.tailnet, .internet])
        XCTAssertEqual(requests[0].request.url?.absoluteString, "wss://mac.example.test/api/v1/voice/duplex")
        XCTAssertEqual(requests[1].request.url?.absoluteString, "wss://mac.example.test:10000/api/v1/voice/duplex")
        for (_, req) in requests {
            XCTAssertEqual(req.networkServiceType, .avStreaming)
            XCTAssertEqual(req.value(forHTTPHeaderField: "X-Cantrip-Device"), deviceID)
            XCTAssertNotNil(req.value(forHTTPHeaderField: "X-Cantrip-Signature"))
        }
    }

    @MainActor
    func testWatchDuplexControllerActivatesAudioBeforeWebSocketAndTargetsFamiliar() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: URL(string: "https://mac.example.test:10000"),
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "copilot-voice")
        }

        var timeline: [String] = []
        var sentStartJSON: String?
        controller.audioStarter = {
            timeline.append("audio_start")
        }
        controller.socketConnector = { request, startJSON in
            timeline.append("ws_connect:\(request.url?.port ?? 443)")
            sentStartJSON = startJSON
            return nil
        }
        controller.telemetryReporter = { _, _, _, _ in }

        let started = await controller.start(client: client) { reason in
            XCTFail("Unexpected fallback: \(reason)")
        }
        XCTAssertTrue(started)
        XCTAssertEqual(timeline, ["audio_start", "ws_connect:443"], "TN3135 requires activating AVAudioSession before WebSocket connect")
        XCTAssertEqual(controller.mode, .live(model: "copilot-voice"))
        XCTAssertEqual(controller.lastConnectedRoute, .tailnet)

        let payloadData = try XCTUnwrap(sentStartJSON?.data(using: .utf8))
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: payloadData) as? [String: Any])
        let hint = try XCTUnwrap(payload["systemHint"] as? String)
        XCTAssertTrue(hint.localizedCaseInsensitiveContains("familiar"), "Watch duplex must target Familiar pipeline: \(hint)")
    }

    @MainActor
    func testWatchDuplexControllerFailsOverToInternetRouteAndReportsDiagnosticsOnTotalFailure() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: URL(string: "https://mac.example.test:10000"),
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        // 1. Tailnet fails -> automatically fails over to :10000 internet Funnel route and succeeds.
        let failoverController = WatchDuplexController()
        failoverController.skipAudioEngineForTests = true
        failoverController.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "copilot-voice")
        }
        failoverController.audioStarter = {}
        failoverController.telemetryReporter = { _, _, _, _ in }
        var triedPorts: [Int] = []
        failoverController.socketConnector = { request, _ in
            let port = request.url?.port ?? 443
            triedPorts.append(port)
            if port == 443 { throw URLError(.cannotConnectToHost) }
            return nil
        }

        let succeeded = await failoverController.start(client: client) { reason in
            XCTFail("Should have failed over to internet route instead of falling back: \(reason)")
        }
        XCTAssertTrue(succeeded)
        XCTAssertEqual(triedPorts, [443, 10000])
        XCTAssertEqual(failoverController.lastConnectedRoute, .internet)
        XCTAssertEqual(WatchSettings.lastRoute, .internet)

        // 2. When both routes fail, surfaces explicit diagnostics and emits host telemetry.
        WatchSettings.lastRoute = nil
        let failingController = WatchDuplexController()
        failingController.skipAudioEngineForTests = true
        failingController.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "copilot-voice")
        }
        failingController.audioStarter = {}
        failingController.socketConnector = { _, _ in
            throw NSError(domain: NSPOSIXErrorDomain, code: 50, userInfo: nil)
        }
        var telemetryEvents: [(String, String?)] = []
        failingController.telemetryReporter = { event, _, reason, _ in
            telemetryEvents.append((event, reason))
        }
        var fallbackReason: String?
        let failedStart = await failingController.start(client: client) { reason in
            fallbackReason = reason
        }
        XCTAssertFalse(failedStart)
        XCTAssertNotNil(fallbackReason)
        XCTAssertTrue(fallbackReason?.contains("tailnet: POSIX 50") == true, "got: \(fallbackReason ?? "")")
        XCTAssertTrue(fallbackReason?.contains("internet: POSIX 50") == true, "got: \(fallbackReason ?? "")")
        XCTAssertEqual(failingController.lastFallbackReason, fallbackReason)
        XCTAssertEqual(telemetryEvents.first?.0, "duplex_fallback")
    }

    @MainActor
    func testWatchDuplexControllerAbortsBeforeSocketWhenAudioActivationFails() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        let controller = WatchDuplexController()
        controller.skipAudioEngineForTests = true
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "copilot-voice")
        }
        controller.audioStarter = { throw CantripWatchError.recordingFailed }
        var socketCalled = false
        controller.socketConnector = { _, _ in
            socketCalled = true
            return nil
        }
        controller.telemetryReporter = { _, _, _, _ in }

        var reason: String?
        let started = await controller.start(client: client) { reason = $0 }
        XCTAssertFalse(started)
        XCTAssertFalse(socketCalled, "Must never open WebSocket if TN3135 audio session activation fails")
        XCTAssertTrue(reason?.contains("Audio session failed") == true)
    }

    func testWatchFaceDisplayStateTransitionsAcrossAllFourStates() {
        // State 1: Wrist raised, idle -> Full-screen Pip idle face
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: false, isDuplexConnecting: false,
                phase: .ready, hasPendingApproval: false, hasExpandedSurface: false, hasActiveSurfaces: false
            ),
            .idleClock
        )
        // Non-urgent surfaces stay hidden in idle when not expanded -> still full-screen idle Pip
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: false, isDuplexConnecting: false,
                phase: .ready, hasPendingApproval: false, hasExpandedSurface: false, hasActiveSurfaces: true
            ),
            .idleClock
        )
        // State 2: Active Familiar duplex (listening / speaking / connecting) -> Full-screen Pip voice mode
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: true, isDuplexConnecting: false,
                phase: .listening, hasPendingApproval: false, hasExpandedSurface: false, hasActiveSurfaces: false
            ),
            .activeVoice
        )
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: false, isDuplexConnecting: true,
                phase: .ready, hasPendingApproval: false, hasExpandedSurface: false, hasActiveSurfaces: false
            ),
            .activeVoice
        )
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: true, isDuplexConnecting: false,
                phase: .speaking, hasPendingApproval: false, hasExpandedSurface: true, hasActiveSurfaces: false
            ),
            .activeVoice,
            "Resolved surfaces must return immediately to full-screen Pip during active duplex"
        )
        // State 3: Urgent pending approval interrupts BOTH idle and active duplex into interactive card mode
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: false, isDuplexConnecting: false,
                phase: .ready, hasPendingApproval: true, hasExpandedSurface: false, hasActiveSurfaces: true
            ),
            .activeSurface
        )
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: true, isDuplexConnecting: false,
                phase: .listening, hasPendingApproval: true, hasExpandedSurface: false, hasActiveSurfaces: true
            ),
            .activeSurface
        )
        // State 3: Expanded active interactive surface -> Interactive surface mode
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: false, isDuplexLive: false, isDuplexConnecting: false,
                phase: .ready, hasPendingApproval: false, hasExpandedSurface: true, hasActiveSurfaces: true
            ),
            .activeSurface
        )
        // State 4: Wrist down (isLuminanceReduced) ALWAYS shows OLED Always-On Display
        XCTAssertEqual(
            WatchFaceDisplayState.resolve(
                isLuminanceReduced: true, isDuplexLive: true, isDuplexConnecting: false,
                phase: .speaking, hasPendingApproval: true, hasExpandedSurface: true, hasActiveSurfaces: true
            ),
            .alwaysOn
        )
    }

    func testWatchCornerButtonsAndFullScreenMascotFitEveryWatchSizeWithoutClipping() {
        let sizes: [(name: String, size: CGSize)] = [
            ("40mm", CGSize(width: 162, height: 197)),
            ("41mm", CGSize(width: 176, height: 215)),
            ("42mm", CGSize(width: 187, height: 223)),
            ("45mm", CGSize(width: 198, height: 242)),
            ("46mm", CGSize(width: 208, height: 248)),
            ("Ultra 49mm", CGSize(width: 205, height: 251)),
        ]

        for (name, size) in sizes {
            let metrics = WatchCornerButtonMetrics(screenSize: size)
            let layout = WatchFullScreenMascotLayout(canvasSize: size)

            // Pip fills the screen generously (hood >= 80% of screen width, not a tiny circle).
            XCTAssertGreaterThanOrEqual(
                layout.hoodBounds.width, size.width * 0.80,
                "\(name): Pip hood should fill the Watch screen width"
            )

            // Comfortable tap targets across every display size.
            XCTAssertGreaterThanOrEqual(metrics.settingsDiameter, 34, "\(name) settings button")
            XCTAssertGreaterThanOrEqual(metrics.duplexDiameter, 38, "\(name) duplex corner buttons")

            // Zero clipping against rounded Watch screen corners.
            XCTAssertGreaterThan(metrics.cornerClearance(for: metrics.settingsFrame), 3.0, "\(name) settings corner clearance")
            XCTAssertGreaterThan(metrics.cornerClearance(for: metrics.muteFrame), 3.0, "\(name) mute corner clearance")
            XCTAssertGreaterThan(metrics.cornerClearance(for: metrics.endFrame), 3.0, "\(name) end corner clearance")

            // Bottom-left Mute and bottom-right End sit cleanly apart and never overlap Pip's face.
            XCTAssertLessThan(metrics.muteFrame.maxX + 24, metrics.endFrame.minX, "\(name) mute/end horizontal gap")
            XCTAssertFalse(metrics.muteFrame.intersects(layout.faceBounds), "\(name) mute must not overlap Pip face")
            XCTAssertFalse(metrics.endFrame.intersects(layout.faceBounds), "\(name) end must not overlap Pip face")
            XCTAssertFalse(metrics.settingsFrame.intersects(layout.faceBounds), "\(name) settings must not overlap Pip face")
        }
    }

    func testWatchFaceFormattersReflectLiveData() {
        XCTAssertEqual(WatchFaceFormatter.statusPillText(workingTabCount: 3, totalTabCount: 5, duplexReady: true), "3 TABS")
        XCTAssertEqual(WatchFaceFormatter.statusPillText(workingTabCount: 0, totalTabCount: 1, duplexReady: true), "1 TAB")
        XCTAssertEqual(WatchFaceFormatter.statusPillText(workingTabCount: 0, totalTabCount: 0, duplexReady: true), "DUPLEX")
        XCTAssertEqual(WatchFaceFormatter.statusPillText(workingTabCount: 0, totalTabCount: 0, duplexReady: false), "READY")

        XCTAssertEqual(
            WatchFaceFormatter.alwaysOnStatusLine(
                hasPendingApproval: false, isDuplexLive: false, workingTabCount: 3, totalTabCount: 4, duplexReady: true
            ),
            "3 tabs working · duplex ready"
        )
        XCTAssertEqual(
            WatchFaceFormatter.alwaysOnStatusLine(
                hasPendingApproval: true, isDuplexLive: false, workingTabCount: 3, totalTabCount: 4, duplexReady: true
            ),
            "Approval waiting"
        )
    }

    func testPendantAlwaysOnAppearanceDistinguishesIdleLiveVoiceAndApprovalOnPureOLED() {
        // 1. Pendant idle: full-screen calm awake mascot on pure #000000 OLED, zero high-freq animation, no top badge clutter
        let idle = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: true, mascotName: "Luma",
            isDuplexLive: false, isDuplexConnecting: false, duplexMuted: false,
            phase: .ready, hasPendingApproval: false,
            workingTabCount: 0, totalTabCount: 3, duplexReady: true
        )
        XCTAssertEqual(idle.style, .pendantFullScreen)
        XCTAssertEqual(idle.voiceStatus, .idle)
        XCTAssertFalse(idle.isLiveVoice)
        XCTAssertEqual(idle.mascotMood, .idle)
        XCTAssertNil(idle.badgeText)
        XCTAssertFalse(idle.showsLivePerimeterGlow)
        XCTAssertTrue(idle.usesPureBlackBackdrop)
        XCTAssertFalse(idle.allowsHighFrequencyAnimation)
        XCTAssertEqual(idle.bottomCaption, "Luma · Ready")
        XCTAssertLessThan(idle.mascotOpacity, 0.60)
        XCTAssertLessThan(idle.mascotSaturation, 0.80)

        // Idle with working tabs shows count cleanly
        let idleWorking = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: true, mascotName: "Perry",
            isDuplexLive: false, isDuplexConnecting: false, duplexMuted: false,
            phase: .ready, hasPendingApproval: false,
            workingTabCount: 2, totalTabCount: 4, duplexReady: true
        )
        XCTAssertEqual(idleWorking.bottomCaption, "Perry · 2 tabs working")

        // 2. Live duplex listening: awake, higher OLED visibility than idle, clear LIVE · LISTENING pill & glow
        let listening = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: true, mascotName: "Luma",
            isDuplexLive: true, isDuplexConnecting: false, duplexMuted: false,
            phase: .listening, hasPendingApproval: false,
            workingTabCount: 0, totalTabCount: 3, duplexReady: true
        )
        XCTAssertEqual(listening.voiceStatus, .listening)
        XCTAssertTrue(listening.isLiveVoice)
        XCTAssertEqual(listening.mascotMood, .listening)
        XCTAssertEqual(listening.badgeText, "LIVE · LISTENING")
        XCTAssertTrue(listening.showsLivePerimeterGlow)
        XCTAssertGreaterThan(listening.mascotOpacity, idle.mascotOpacity)
        XCTAssertFalse(listening.allowsHighFrequencyAnimation)

        // 3. Live duplex speaking: happy awake speaking pose & LIVE · SPEAKING badge
        let speaking = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: true, mascotName: "Luma",
            isDuplexLive: true, isDuplexConnecting: false, duplexMuted: false,
            phase: .speaking, hasPendingApproval: false,
            workingTabCount: 0, totalTabCount: 3, duplexReady: true
        )
        XCTAssertEqual(speaking.voiceStatus, .speaking)
        XCTAssertEqual(speaking.mascotMood, .speaking)
        XCTAssertEqual(speaking.badgeText, "LIVE · SPEAKING")
        XCTAssertEqual(speaking.bottomCaption, "Luma speaking")

        // 4. Live duplex muted: dimmed lower-saturation cue & LIVE · MUTED pill
        let muted = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: true, mascotName: "Luma",
            isDuplexLive: true, isDuplexConnecting: false, duplexMuted: true,
            phase: .listening, hasPendingApproval: false,
            workingTabCount: 0, totalTabCount: 3, duplexReady: true
        )
        XCTAssertEqual(muted.voiceStatus, .muted)
        XCTAssertTrue(muted.isLiveVoice)
        XCTAssertEqual(muted.mascotMood, .idle)
        XCTAssertEqual(muted.badgeText, "LIVE · MUTED")
        XCTAssertLessThan(muted.mascotOpacity, listening.mascotOpacity)

        // 5. Pending approval overrides voice badge with high-visibility APPROVAL cue
        let approval = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: true, mascotName: "Luma",
            isDuplexLive: true, isDuplexConnecting: false, duplexMuted: false,
            phase: .listening, hasPendingApproval: true,
            workingTabCount: 1, totalTabCount: 3, duplexReady: true
        )
        XCTAssertEqual(approval.voiceStatus, .approvalWaiting)
        XCTAssertEqual(approval.mascotMood, .waitingForApproval)
        XCTAssertEqual(approval.badgeText, "APPROVAL")
        XCTAssertTrue(approval.showsLivePerimeterGlow)

        // 6. Disabling Pendant Always-On restores classic clock+wireframe style
        let classic = WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: false, mascotName: "Luma",
            isDuplexLive: false, isDuplexConnecting: false, duplexMuted: false,
            phase: .ready, hasPendingApproval: false,
            workingTabCount: 0, totalTabCount: 0, duplexReady: true
        )
        XCTAssertEqual(classic.style, .classicClock)

        // 7. OLED palette override zeroes both background stops to #000000 while preserving mascot colors
        let customPalette = CantripHostMascotPalette(
            bgTop: "#33141E", bgBottom: "#120810", primary: "#FFF1E6",
            secondary: "#E85D3F", accent: "#FFB703", eye: "#7BF1A8",
            cheek: "#FF6B6B", ink: "#240B14"
        )
        let oledPalette = WatchPendantAlwaysOnMascotView.oledBlackPalette(from: customPalette)
        XCTAssertEqual(oledPalette.bgTop, "#000000")
        XCTAssertEqual(oledPalette.bgBottom, "#000000")
        XCTAssertEqual(oledPalette.primary, customPalette.primary)
        XCTAssertEqual(oledPalette.accent, customPalette.accent)
        XCTAssertEqual(oledPalette.eye, customPalette.eye)
    }

    @MainActor
    func testPendantSettingDefaultAndBackgroundDuplexAudioPreservation() {
        let defaults = UserDefaults.standard
        let saved = defaults.object(forKey: WatchSettings.pendantAlwaysOnKey)
        defer {
            if let saved { defaults.set(saved, forKey: WatchSettings.pendantAlwaysOnKey) }
            else { defaults.removeObject(forKey: WatchSettings.pendantAlwaysOnKey) }
        }
        defaults.removeObject(forKey: WatchSettings.pendantAlwaysOnKey)
        XCTAssertTrue(WatchSettings.pendantAlwaysOnEnabled, "Pendant Always-On should default to enabled")
        WatchSettings.pendantAlwaysOnEnabled = false
        XCTAssertFalse(WatchSettings.pendantAlwaysOnEnabled)
        WatchSettings.pendantAlwaysOnEnabled = true
        XCTAssertTrue(WatchSettings.pendantAlwaysOnEnabled)

        XCTAssertTrue(WatchVoiceModel.shouldKeepDuplexAliveInBackground(isDuplexLive: true, isDuplexConnecting: false))
        XCTAssertTrue(WatchVoiceModel.shouldKeepDuplexAliveInBackground(isDuplexLive: false, isDuplexConnecting: true))
        XCTAssertFalse(WatchVoiceModel.shouldKeepDuplexAliveInBackground(isDuplexLive: false, isDuplexConnecting: false))

        // Selecting a built-in plush outfit (e.g. dinoHoodie) must NOT fall back to Luma dynamic vector summary
        let savedProfile = WatchSettings.cachedMascotProfile
        let savedCatalog = WatchSettings.cachedMascotCatalog
        let savedOutfit = UserDefaults.standard.string(forKey: WatchMascotOutfit.storageKey)
        defer {
            WatchSettings.cachedMascotProfile = savedProfile
            WatchSettings.cachedMascotCatalog = savedCatalog
            if let savedOutfit { UserDefaults.standard.set(savedOutfit, forKey: WatchMascotOutfit.storageKey) }
            else { UserDefaults.standard.removeObject(forKey: WatchMascotOutfit.storageKey) }
        }
        WatchSettings.cachedMascotCatalog = [.lumaSummary]
        WatchSettings.cachedMascotProfile = CantripHostMascotProfile(name: "Perry", activeMascotID: "dinoHoodie", updatedAt: 1, revision: "r1")
        let model = WatchVoiceModel()
        XCTAssertNil(model.activeMascotSummary, "Built-in plush outfit must not be overridden by .lumaSummary fallback")
        XCTAssertEqual(model.mascotName, "Perry")
    }

    @MainActor
    func testSubsequentWeatherSurfacePushReexpandsCardAfterCollapseWithoutPollReopening() async throws {
        func makeWeatherJSON(id: String, place: String, temp: Int, updatedAt: String) -> String {
            """
            {"version":1,"id":"\(id)","kind":"weather","title":"\(place)","priority":60,"status":"active","updatedAt":"\(updatedAt)","blocks":[{"type":"weather","weather":{"place":"\(place)","unit":"F","isDay":true,"conditionCode":0,"currentTemp":\(temp),"condition":"Clear","symbol":"sun.max.fill","high":\(temp),"low":40,"hourly":[],"daily":[],"attribution":"Weather data by Open-Meteo.com"}}]}
            """
        }

        let initialJSON = makeWeatherJSON(id: "weather-portland", place: "Portland, OR", temp: 56, updatedAt: "2026-12-06T22:08:13.000Z")
        var polledSurfaceJSON = initialJSON
        let mac = StubMac { request, _ in
            if request.url?.path == "/api/v1/voice/surfaces" {
                let body = #"{"version":1,"pendingInputCount":0,"surfaces":["# + polledSurfaceJSON + #"]}"#
                return (200, Data(body.utf8))
            }
            return (200, Data(#"{"ok":true}"#.utf8))
        }
        let testConfig = CantripWatchConfiguration(
            deviceID: deviceID,
            tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
            internet: nil,
            serverName: "Mac"
        )
        let savedConfig = WatchSettings.configuration
        WatchSettings.save(testConfig)
        defer {
            if let savedConfig { WatchSettings.save(savedConfig) } else { WatchSettings.clear() }
        }
        let client = CantripWatchClient(
            configuration: testConfig,
            signer: SoftwareDeviceSigner(key: key),
            transport: { try mac.answer($0) }
        )

        let model = WatchVoiceModel()
        model.setClientForTests(client)
        model.duplex.skipAudioEngineForTests = true
        model.duplex.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "Copilot · haiku-5.5")
        }
        model.duplex.requestBuilder = {
            URLRequest(url: URL(string: "wss://mac.example.test/api/v1/voice/duplex")!)
        }
        model.duplex.socketConnector = { _, _ in nil }
        model.duplex.telemetryReporter = { _, _, _, _ in }

        let started = await model.duplex.start(client: client) { reason in
            XCTFail("Unexpected fallback: \(reason)")
        }
        XCTAssertTrue(started)
        XCTAssertTrue(model.isDuplexLive)
        XCTAssertFalse(model.isCardModeExpanded)

        // 1. First weather ask pushes weather-portland -> expands card mode.
        let event1 = try XCTUnwrap(DuplexVoiceControlEvent.parse(#"{"type":"watch.surface","surface":\#(initialJSON)}"#))
        model.duplex.handleControlEvent(event1)
        XCTAssertTrue(model.isCardModeExpanded)
        XCTAssertEqual(model.faceDisplayState(isLuminanceReduced: false), .activeSurface)
        XCTAssertEqual(model.surfacePresentationToken, 1)

        // 2. User taps back to mascot -> collapses card mode while surface stays cached.
        model.isCardModeExpanded = false
        XCTAssertEqual(model.faceDisplayState(isLuminanceReduced: false), .activeVoice)

        // Each poll also asks for pending decisions, so count only the surface requests.
        func surfacePolls() -> Int { mac.requests.count { $0.0.url?.path == "/api/v1/voice/surfaces" } }

        // 3. Background 5s poll returns the SAME unchanged surface -> must NOT re-open card mode.
        let pollsBeforeUnchanged = surfacePolls()
        await model.syncSurfaces()
        XCTAssertEqual(surfacePolls(), pollsBeforeUnchanged + 1)
        XCTAssertFalse(model.isCardModeExpanded, "Unchanged background poll must not pop dismissed card back open")

        // 4. Subsequent weather ask pushes the same surface ID again over WebSocket -> MUST re-expand!
        let secondJSON = makeWeatherJSON(id: "weather-portland", place: "Portland, OR", temp: 56, updatedAt: "2026-12-06T22:08:40.000Z")
        let event2 = try XCTUnwrap(DuplexVoiceControlEvent.parse(#"{"type":"watch.surface","surface":\#(secondJSON)}"#))
        model.duplex.handleControlEvent(event2)
        XCTAssertTrue(model.isCardModeExpanded, "Repeat live weather push with same surface ID must re-expand card mode")
        XCTAssertEqual(model.faceDisplayState(isLuminanceReduced: false), .activeSurface)
        XCTAssertEqual(model.surfacePresentationToken, 2)

        // 5. Collapse again; if a WebSocket push is missed, a newer updatedAt on poll still re-expands while live.
        model.isCardModeExpanded = false
        polledSurfaceJSON = makeWeatherJSON(id: "weather-portland", place: "Portland, OR", temp: 57, updatedAt: "2026-12-06T22:09:10.000Z")
        let pollsBeforeFresh = surfacePolls()
        await model.syncSurfaces()
        XCTAssertEqual(surfacePolls(), pollsBeforeFresh + 1)
        XCTAssertTrue(model.isCardModeExpanded, "Freshly republished updatedAt on sync must re-expand during active voice")
        XCTAssertEqual(model.surfacePresentationToken, 3)

        // 6. Switching to another city and asking for Portland again sorts Portland back on top.
        let denverJSON = makeWeatherJSON(id: "weather-denver", place: "Denver, CO", temp: 53, updatedAt: "2026-12-06T22:09:20.000Z")
        let eventDenver = try XCTUnwrap(DuplexVoiceControlEvent.parse(#"{"type":"watch.surface","surface":\#(denverJSON)}"#))
        model.duplex.handleControlEvent(eventDenver)
        XCTAssertEqual(model.surfaces.first?.id, "weather-denver")

        let thirdPortlandJSON = makeWeatherJSON(id: "weather-portland", place: "Portland, OR", temp: 56, updatedAt: "2026-12-06T22:09:30.000Z")
        let eventPortland3 = try XCTUnwrap(DuplexVoiceControlEvent.parse(#"{"type":"watch.surface","surface":\#(thirdPortlandJSON)}"#))
        model.duplex.handleControlEvent(eventPortland3)
        XCTAssertEqual(model.surfaces.first?.id, "weather-portland")

        // 7. When idle, background sync of a non-approval weather card must stay collapsed on the mascot face.
        model.stopDuplex()
        model.isCardModeExpanded = false
        polledSurfaceJSON = makeWeatherJSON(id: "weather-seattle", place: "Seattle, WA", temp: 50, updatedAt: "2026-12-06T22:10:00.000Z")
        let pollsBeforeIdle = surfacePolls()
        await model.syncSurfaces()
        XCTAssertEqual(surfacePolls(), pollsBeforeIdle + 1)
        XCTAssertFalse(model.isCardModeExpanded, "Idle Watch must not auto-expand non-approval surfaces on poll")
    }
}

final class WatchDuplexAudioEngineTests: XCTestCase {
    private let key = P256.Signing.PrivateKey()
    private let deviceID = "6F1C2A4E-0000-4000-8000-000000000002"

    override func setUp() {
        WatchSettings.lastRoute = nil
    }

    override func tearDown() {
        WatchSettings.lastRoute = nil
    }

    private final class StubWatchAudioBackend: WatchDuplexAudioBackend {
        private let lock = NSLock()
        private var _isEngineRunning = false
        private var _route = WatchAudioRouteSnapshot(inputs: ["MicrophoneBuiltIn"], outputs: ["Speaker"], isInputAvailable: true)
        private var _events: [String] = []
        private var _startedStrategies: [WatchDuplexAudioEngine.CaptureStrategy] = []
        private var _captureCallback: ((AVAudioPCMBuffer) -> Void)?
        private var _playbackResetFlags: [Bool] = []
        private var _scheduledPlaybackSamples: Int = 0
        private var _onInterruptionBegan: (() -> Void)?
        private var _onInterruptionEnded: ((Bool) -> Void)?

        var onActivateAsync: (() -> WatchAudioRouteSnapshot?)?
        var onSetActive: ((Bool, Int) -> WatchAudioRouteSnapshot?)?
        var onStartGraph: ((WatchDuplexAudioEngine.CaptureStrategy, @escaping (AVAudioPCMBuffer) -> Void) throws -> WatchAudioStartedFormats)?
        var holdPlaybackCompletions = false
        private var pendingPlaybackCompletions: [() -> Void] = []
        private var setActiveTrueCalls = 0

        var isEngineRunning: Bool {
            lock.lock(); defer { lock.unlock() }; return _isEngineRunning
        }

        var events: [String] {
            lock.lock(); defer { lock.unlock() }; return _events
        }

        var playbackResetFlags: [Bool] {
            lock.lock(); defer { lock.unlock() }; return _playbackResetFlags
        }

        var scheduledPlaybackSamples: Int {
            lock.lock(); defer { lock.unlock() }; return _scheduledPlaybackSamples
        }

        var startedStrategies: [WatchDuplexAudioEngine.CaptureStrategy] {
            lock.lock(); defer { lock.unlock() }; return _startedStrategies
        }

        func setRoute(_ route: WatchAudioRouteSnapshot) {
            lock.lock(); _route = route; lock.unlock()
        }

        func routeSnapshot() -> WatchAudioRouteSnapshot {
            lock.lock(); defer { lock.unlock() }; return _route
        }

        func setCategory(
            _ category: AVAudioSession.Category,
            mode: AVAudioSession.Mode,
            options: AVAudioSession.CategoryOptions
        ) throws {
            lock.lock()
            _events.append("setCategory:\(mode.rawValue):\(options.rawValue)")
            lock.unlock()
        }

        func setPrefersNoInterruptionsFromSystemAlerts(_ prefers: Bool) {
            lock.lock()
            _events.append("prefersNoInterruptions:\(prefers)")
            lock.unlock()
        }

        func activateSessionAsync() async throws {
            lock.lock()
            _events.append("activateAsync")
            let handler = onActivateAsync
            lock.unlock()
            if let nextRoute = handler?() {
                setRoute(nextRoute)
            }
        }

        func setSessionActive(_ active: Bool, options: AVAudioSession.SetActiveOptions) throws {
            lock.lock()
            _events.append("setActive:\(active)")
            if active { setActiveTrueCalls += 1 }
            let count = setActiveTrueCalls
            let handler = onSetActive
            lock.unlock()
            if let nextRoute = handler?(active, count) {
                setRoute(nextRoute)
            }
        }

        func startGraph(
            strategy: WatchDuplexAudioEngine.CaptureStrategy,
            playbackSampleRate: Double,
            onCapturedMono: @escaping (AVAudioPCMBuffer) -> Void
        ) throws -> WatchAudioStartedFormats {
            lock.lock()
            _events.append("startGraph:\(strategy.rawValue)")
            _startedStrategies.append(strategy)
            _captureCallback = onCapturedMono
            let handler = onStartGraph
            lock.unlock()

            let formats: WatchAudioStartedFormats
            if let handler {
                formats = try handler(strategy, onCapturedMono)
            } else {
                formats = WatchAudioStartedFormats(
                    outputChannelCount: 1,
                    outputSampleRate: 48_000,
                    outputCommonFormatRaw: AVAudioCommonFormat.pcmFormatFloat32.rawValue,
                    outputInterleaved: false,
                    hwChannelCount: 1,
                    hwSampleRate: 48_000,
                    hardwareAECEnabled: strategy.wantsVoiceProcessing,
                    voiceProcessingDegraded: !strategy.wantsVoiceProcessing
                )
            }
            lock.lock()
            _isEngineRunning = true
            lock.unlock()
            return formats
        }

        func emitMonoBuffer(_ buffer: AVAudioPCMBuffer) {
            lock.lock()
            let cb = _captureCallback
            lock.unlock()
            cb?(buffer)
        }

        func teardownGraph() {
            lock.lock()
            _isEngineRunning = false
            _captureCallback = nil
            lock.unlock()
        }

        func pauseGraph() {
            lock.lock()
            _isEngineRunning = false
            lock.unlock()
        }

        func schedulePlayback(buffer: AVAudioPCMBuffer, resetPlayer: Bool, completion: @escaping () -> Void) {
            lock.lock()
            _playbackResetFlags.append(resetPlayer)
            _scheduledPlaybackSamples += Int(buffer.frameLength)
            let hold = holdPlaybackCompletions
            if hold {
                pendingPlaybackCompletions.append(completion)
            }
            lock.unlock()
            if !hold {
                completion()
            }
        }

        func flushPlayback(resumeIfRunning: Bool) {}

        func installObservers(
            onConfigChange: @escaping () -> Void,
            onRouteChange: @escaping (AVAudioSession.RouteChangeReason) -> Void,
            onInterruptionBegan: @escaping () -> Void,
            onInterruptionEnded: @escaping (Bool) -> Void,
            onMediaReset: @escaping () -> Void
        ) {
            lock.lock()
            _onInterruptionBegan = onInterruptionBegan
            _onInterruptionEnded = onInterruptionEnded
            lock.unlock()
        }

        func removeObservers() {
            lock.lock()
            _onInterruptionBegan = nil
            _onInterruptionEnded = nil
            lock.unlock()
        }

        func simulateInterruptionBegan() {
            lock.lock()
            let cb = _onInterruptionBegan
            lock.unlock()
            cb?()
        }

        func simulateInterruptionEnded(shouldResume: Bool) {
            lock.lock()
            let cb = _onInterruptionEnded
            lock.unlock()
            cb?(shouldResume)
        }
    }

    private static func makeMonoFloatBuffer(sampleRate: Double = 24_000, frames: Int = 480, amplitude: Float) throws -> AVAudioPCMBuffer {
        let format = try XCTUnwrap(AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: sampleRate,
            channels: 1,
            interleaved: false
        ))
        let buffer = try XCTUnwrap(AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(frames)))
        buffer.frameLength = AVAudioFrameCount(frames)
        let dst = try XCTUnwrap(buffer.floatChannelData?[0])
        if amplitude == 0 {
            dst.initialize(repeating: 0, count: frames)
        } else {
            for i in 0..<frames {
                dst[i] = Float(sin(2.0 * .pi * 440.0 * Double(i) / sampleRate)) * amplitude
            }
        }
        return buffer
    }

    private static func parseTelemetryJSON(_ json: String) -> (event: String, strategy: String, detail: String)? {
        guard let data = json.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (obj["type"] as? String) == "audio.telemetry",
              let event = obj["event"] as? String,
              let strategy = obj["strategy"] as? String,
              let detail = obj["detail"] as? String else { return nil }
        return (event, strategy, detail)
    }

    func testCaptureStrategyFallbackChainOrderAndSessionSettings() {
        typealias Strategy = WatchDuplexAudioEngine.CaptureStrategy

        XCTAssertEqual(Strategy.sinkVoiceProcessing.rawValue, "sink+vpio")
        XCTAssertEqual(Strategy.tapVoiceProcessing.rawValue, "tap+vpio")
        XCTAssertEqual(Strategy.tapVoiceChat.rawValue, "tap+voiceChat")
        XCTAssertEqual(Strategy.tapDefault.rawValue, "tap+default")

        // Exact fallback order: sink+vpio -> tap+vpio -> tap+voiceChat -> tap+default -> nil.
        XCTAssertEqual(Strategy.sinkVoiceProcessing.nextFallback, .tapVoiceProcessing)
        XCTAssertEqual(Strategy.tapVoiceProcessing.nextFallback, .tapVoiceChat)
        XCTAssertEqual(Strategy.tapVoiceChat.nextFallback, .tapDefault)
        XCTAssertNil(Strategy.tapDefault.nextFallback)

        // VPIO & AVAudioSinkNode flags.
        XCTAssertTrue(Strategy.sinkVoiceProcessing.usesSinkNode)
        XCTAssertTrue(Strategy.sinkVoiceProcessing.wantsVoiceProcessing)
        XCTAssertFalse(Strategy.tapVoiceProcessing.usesSinkNode)
        XCTAssertTrue(Strategy.tapVoiceProcessing.wantsVoiceProcessing)
        XCTAssertFalse(Strategy.tapVoiceChat.wantsVoiceProcessing)
        XCTAssertFalse(Strategy.tapDefault.wantsVoiceProcessing)

        // Session mode & options: tap+default matches WatchRecorder (.default, no extra options).
        XCTAssertEqual(Strategy.sinkVoiceProcessing.sessionMode, .voiceChat)
        XCTAssertEqual(Strategy.tapVoiceProcessing.sessionMode, .voiceChat)
        XCTAssertEqual(Strategy.tapVoiceChat.sessionMode, .voiceChat)
        XCTAssertEqual(Strategy.tapDefault.sessionMode, .default)
        XCTAssertEqual(Strategy.tapDefault.sessionOptions, [])
    }

    func testAudioEngineActivatesRecordingInputWhenAsyncActivateLeavesInputsEmpty() async throws {
        // Case 1: async activate leaves inputs empty (`none->Speaker`), matching real Watch Ultra logs;
        // explicit `setActive(true)` attaches MicrophoneBuiltIn while preserving TN3135 async activation first.
        let backend = StubWatchAudioBackend()
        backend.setRoute(WatchAudioRouteSnapshot(inputs: [], outputs: ["Speaker"], isInputAvailable: true))
        backend.onActivateAsync = {
            WatchAudioRouteSnapshot(inputs: [], outputs: ["Speaker"], isInputAvailable: true)
        }
        backend.onSetActive = { active, _ in
            if active {
                return WatchAudioRouteSnapshot(inputs: ["MicrophoneBuiltIn"], outputs: ["Speaker"], isInputAvailable: true)
            }
            return nil
        }

        let engine = WatchDuplexAudioEngine(backend: backend, watchdogInterval: 5.0)
        var telemetry: [(event: String, strategy: String, detail: String)] = []
        let telemetryLock = NSLock()
        engine.onTelemetry = { event, strategy, detail in
            telemetryLock.lock()
            telemetry.append((event, strategy, detail))
            telemetryLock.unlock()
        }

        try await engine.start()
        defer { engine.stop() }

        let events = backend.events
        let activateIdx = try XCTUnwrap(events.firstIndex(of: "activateAsync"))
        let setActiveIdx = try XCTUnwrap(events.firstIndex(of: "setActive:true"))
        let graphIdx = try XCTUnwrap(events.firstIndex(of: "startGraph:sink+vpio"))
        XCTAssertLessThan(activateIdx, setActiveIdx, "TN3135 async activate must run before sync setActive(true)")
        XCTAssertLessThan(setActiveIdx, graphIdx, "Mic input must be activated before starting AVAudioEngine graph")

        telemetryLock.lock()
        let started = telemetry.first(where: { $0.event == "started" })
        telemetryLock.unlock()
        let startedEvent = try XCTUnwrap(started)
        XCTAssertEqual(startedEvent.strategy, "sink+vpio")
        XCTAssertTrue(startedEvent.detail.contains("aec=true"))
        XCTAssertTrue(startedEvent.detail.contains("inFmt=1ch/48000Hz"))
        XCTAssertTrue(startedEvent.detail.contains("hwFmt=1ch/48000Hz"))
        XCTAssertTrue(startedEvent.detail.contains("inputs=MicrophoneBuiltIn"))
        XCTAssertTrue(startedEvent.detail.contains("route=MicrophoneBuiltIn->Speaker"))
        XCTAssertTrue(startedEvent.detail.contains("act=async+setActive"))

        // Case 2: first setActive(true) still leaves inputs empty -> recycles session and keeps async activate.
        let recycleBackend = StubWatchAudioBackend()
        recycleBackend.setRoute(WatchAudioRouteSnapshot(inputs: [], outputs: ["Speaker"], isInputAvailable: true))
        recycleBackend.onSetActive = { active, trueCallCount in
            if active && trueCallCount >= 2 {
                return WatchAudioRouteSnapshot(inputs: ["MicrophoneBuiltIn"], outputs: ["Speaker"], isInputAvailable: true)
            }
            return WatchAudioRouteSnapshot(inputs: [], outputs: ["Speaker"], isInputAvailable: true)
        }
        let recycleEngine = WatchDuplexAudioEngine(backend: recycleBackend, watchdogInterval: 5.0)
        var recycleStartedDetail: String?
        recycleEngine.onTelemetry = { event, _, detail in
            if event == "started" { recycleStartedDetail = detail }
        }
        try await recycleEngine.start()
        defer { recycleEngine.stop() }

        XCTAssertGreaterThanOrEqual(recycleBackend.events.filter { $0 == "activateAsync" }.count, 2)
        XCTAssertTrue(recycleBackend.events.contains("setActive:false"))
        XCTAssertTrue(recycleStartedDetail?.contains("inputs=MicrophoneBuiltIn") == true)
        XCTAssertTrue(recycleStartedDetail?.contains("act=async+recycle") == true)
    }

    func testAudioEngineZeroFrameWatchdogEscalatesThroughFallbackChainToTapDefault() async throws {
        let backend = StubWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(backend: backend, watchdogInterval: 0.06)

        let lock = NSLock()
        var telemetry: [(event: String, strategy: String, detail: String)] = []
        var routeChanges: [Bool] = []
        var capturedFrames = 0
        let healthReady = expectation(description: "tap+default emits audio_health")

        engine.onTelemetry = { event, strategy, detail in
            lock.lock()
            telemetry.append((event, strategy, detail))
            let shouldFulfill = (event == "audio_health" && strategy == "tap+default")
            lock.unlock()
            if shouldFulfill { healthReady.fulfill() }
        }
        engine.onRouteChanged = { aecActive, _ in
            lock.lock(); routeChanges.append(aecActive); lock.unlock()
        }
        engine.onCapturedFrame = { frame, rms in
            XCTAssertEqual(frame.count, DuplexVoiceAudioPacket.defaultPCM16FrameBytes)
            XCTAssertGreaterThan(rms, 0.1)
            lock.lock(); capturedFrames += 1; lock.unlock()
        }

        let toneBuffer = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.4)
        backend.onStartGraph = { strategy, onCapturedMono in
            // Only the final fallback (`tap+default`) delivers real audio; earlier strategies emit 0 frames.
            if strategy == .tapDefault {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.01) {
                    for _ in 0..<155 {
                        onCapturedMono(toneBuffer)
                    }
                }
            }
            return WatchAudioStartedFormats(
                outputChannelCount: 1,
                outputSampleRate: 24_000,
                outputCommonFormatRaw: AVAudioCommonFormat.pcmFormatFloat32.rawValue,
                outputInterleaved: false,
                hwChannelCount: 1,
                hwSampleRate: 24_000,
                hardwareAECEnabled: strategy.wantsVoiceProcessing,
                voiceProcessingDegraded: !strategy.wantsVoiceProcessing
            )
        }

        try await engine.start()
        defer { engine.stop() }

        await fulfillment(of: [healthReady], timeout: 3.0)

        XCTAssertEqual(
            backend.startedStrategies,
            [.sinkVoiceProcessing, .tapVoiceProcessing, .tapVoiceChat, .tapDefault]
        )
        XCTAssertEqual(engine.currentStrategy, .tapDefault)
        XCTAssertFalse(engine.hardwareAECEnabled)
        XCTAssertTrue(engine.voiceProcessingDegraded)

        lock.lock()
        let recorded = telemetry
        let frames = capturedFrames
        let aecUpdates = routeChanges
        lock.unlock()

        let escalations = recorded.filter { $0.event == "watchdog_escalate" }
        XCTAssertEqual(escalations.map(\.strategy), ["sink+vpio", "tap+vpio", "tap+voiceChat"])
        XCTAssertTrue(escalations[0].detail.contains("next=tap+vpio"))
        XCTAssertTrue(escalations[0].detail.contains("reason=zero_frames"))
        XCTAssertTrue(escalations[1].detail.contains("next=tap+voiceChat"))
        XCTAssertTrue(escalations[2].detail.contains("next=tap+default"))

        XCTAssertTrue(recorded.contains { $0.event == "first_frame" && $0.strategy == "tap+default" })
        XCTAssertTrue(recorded.contains { $0.event == "audio_health" && $0.strategy == "tap+default" && $0.detail.contains("frames=150") })
        XCTAssertGreaterThanOrEqual(frames, 150)
        XCTAssertEqual(aecUpdates.last, false)
    }

    func testAudioEngineEscalatesOnStartupZeroAudioAndMidCallStallAndRespectsMute() async throws {
        let speech = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.3)
        let silence = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.0)

        // 1. Startup exact-0.0 frames escalate with reason=zero_audio when unmuted,
        //    but do NOT escalate when intentionally muted during an active session.
        let mutedBackend = StubWatchAudioBackend()
        let mutedEngine = WatchDuplexAudioEngine(backend: mutedBackend, watchdogInterval: 0.06)
        try await mutedEngine.start()
        mutedEngine.isMuted = true
        mutedBackend.emitMonoBuffer(silence)
        mutedBackend.emitMonoBuffer(silence)
        try await Task.sleep(nanoseconds: 140_000_000)
        XCTAssertEqual(mutedEngine.currentStrategy, .sinkVoiceProcessing, "Muted mic must not trigger watchdog escalation")
        mutedEngine.stop()
        XCTAssertFalse(mutedEngine.isMuted, "stop() must reset muted state")

        let zeroAudioBackend = StubWatchAudioBackend()
        let zeroAudioEngine = WatchDuplexAudioEngine(backend: zeroAudioBackend, watchdogInterval: 0.06)
        let zeroAudioLock = NSLock()
        var zeroAudioEvents: [(event: String, strategy: String, detail: String)] = []
        let zeroAudioEscalated = expectation(description: "startup zero_audio escalated to tap+vpio")
        zeroAudioEngine.onTelemetry = { event, strategy, detail in
            zeroAudioLock.lock()
            zeroAudioEvents.append((event, strategy, detail))
            let done = (event == "started" && strategy == "tap+vpio")
            zeroAudioLock.unlock()
            if done { zeroAudioEscalated.fulfill() }
        }
        try await zeroAudioEngine.start()
        defer { zeroAudioEngine.stop() }
        zeroAudioBackend.emitMonoBuffer(silence)
        zeroAudioBackend.emitMonoBuffer(silence)
        await fulfillment(of: [zeroAudioEscalated], timeout: 2.0)
        zeroAudioLock.lock()
        let recordedZeroAudio = zeroAudioEvents
        zeroAudioLock.unlock()
        XCTAssertTrue(recordedZeroAudio.contains {
            $0.event == "watchdog_escalate"
                && $0.strategy == "sink+vpio"
                && $0.detail.contains("reason=zero_audio")
                && $0.detail.contains("next=tap+vpio")
        })

        // 2. Mid-call digital-silence stall escalates from sink+vpio -> tap+vpio.
        let midCallBackend = StubWatchAudioBackend()
        let midCallEngine = WatchDuplexAudioEngine(
            backend: midCallBackend,
            watchdogInterval: 5.0,
            midCallZeroFrameLimit: 5
        )

        let lock = NSLock()
        var midCallTelemetry: [(event: String, strategy: String, detail: String)] = []
        let escalated = expectation(description: "mid-call zero stall escalated to tap+vpio")

        midCallEngine.onTelemetry = { event, strategy, detail in
            lock.lock()
            midCallTelemetry.append((event, strategy, detail))
            let done = (event == "started" && strategy == "tap+vpio")
            lock.unlock()
            if done { escalated.fulfill() }
        }

        try await midCallEngine.start()
        defer { midCallEngine.stop() }

        // Real audio clears startup watchdog; then 5 consecutive exact-0.0 frames trigger mid-call stall.
        midCallBackend.emitMonoBuffer(speech)
        for _ in 0..<5 {
            midCallBackend.emitMonoBuffer(silence)
        }

        await fulfillment(of: [escalated], timeout: 2.0)
        lock.lock()
        let midEvents = midCallTelemetry
        lock.unlock()
        XCTAssertEqual(midCallEngine.currentStrategy, .tapVoiceProcessing)
        XCTAssertTrue(midEvents.contains {
            $0.event == "watchdog_escalate"
                && $0.strategy == "sink+vpio"
                && $0.detail.contains("reason=midcall_zero_stall")
                && $0.detail.contains("next=tap+vpio")
        })

        // 3. Exhausting all 4 strategies with 0 frames emits `watchdog_exhausted` and invokes `onCaptureFailed`.
        let deadBackend = StubWatchAudioBackend()
        let deadEngine = WatchDuplexAudioEngine(backend: deadBackend, watchdogInterval: 0.04)
        let exhausted = expectation(description: "watchdog exhausted triggers capture failure")
        var sawExhaustedTelemetry = false
        var failureReason: String?

        deadEngine.onTelemetry = { event, strategy, _ in
            if event == "watchdog_exhausted" && strategy == "tap+default" {
                sawExhaustedTelemetry = true
            }
        }
        deadEngine.onCaptureFailed = { reason in
            failureReason = reason
            exhausted.fulfill()
        }

        try await deadEngine.start()
        defer { deadEngine.stop() }

        await fulfillment(of: [exhausted], timeout: 3.0)
        XCTAssertEqual(
            deadBackend.startedStrategies,
            [.sinkVoiceProcessing, .tapVoiceProcessing, .tapVoiceChat, .tapDefault]
        )
        XCTAssertTrue(sawExhaustedTelemetry)
        XCTAssertNotNil(failureReason)
    }

    @MainActor
    func testWatchDuplexControllerBuffersStartupTelemetryAndDeliversAfterWebSocketConnect() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        let backend = StubWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(backend: backend, watchdogInterval: 0.08)
        let controller = WatchDuplexController(audioEngine: engine)
        controller.permissionRequester = { true }
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "cantrip-voice")
        }
        controller.telemetryReporter = { _, _, _, _ in }

        let lock = NSLock()
        var deliveredJSONs: [String] = []
        var deliveredCountDuringSocketHandshake = -1
        let healthDelivered = expectation(description: "post-connect audio_health telemetry delivered")

        controller.controlMessageSink = { json in
            lock.lock()
            deliveredJSONs.append(json)
            let parsed = Self.parseTelemetryJSON(json)
            let done = (parsed?.event == "audio_health" && parsed?.strategy == "tap+vpio")
            lock.unlock()
            if done { healthDelivered.fulfill() }
        }

        let tone = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.35)
        backend.onStartGraph = { strategy, onCapturedMono in
            if strategy == .tapVoiceProcessing {
                DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 0.01) {
                    for _ in 0..<155 {
                        onCapturedMono(tone)
                    }
                }
            }
            return WatchAudioStartedFormats(
                outputChannelCount: 1,
                outputSampleRate: 48_000,
                outputCommonFormatRaw: AVAudioCommonFormat.pcmFormatFloat32.rawValue,
                outputInterleaved: false,
                hwChannelCount: 1,
                hwSampleRate: 48_000,
                hardwareAECEnabled: strategy.wantsVoiceProcessing,
                voiceProcessingDegraded: !strategy.wantsVoiceProcessing
            )
        }

        controller.socketConnector = { _, _ in
            lock.lock()
            deliveredCountDuringSocketHandshake = deliveredJSONs.count
            lock.unlock()
            return nil
        }

        let started = await controller.start(client: client) { reason in
            XCTFail("Unexpected fallback: \(reason)")
        }
        defer { controller.stop() }
        XCTAssertTrue(started)

        // Startup telemetry fired during TN3135 audioEngine.start() must NOT have been dropped or sent pre-connect.
        XCTAssertEqual(deliveredCountDuringSocketHandshake, 0)

        // Wait for sink+vpio 0-frame watchdog escalation -> tap+vpio -> first_frame -> audio_health.
        await fulfillment(of: [healthDelivered], timeout: 3.0)

        lock.lock()
        let parsedEvents = deliveredJSONs.compactMap(Self.parseTelemetryJSON)
        lock.unlock()

        let eventNames = parsedEvents.map(\.event)
        let startedIdx = try XCTUnwrap(eventNames.firstIndex(of: "started"))
        let connectedIdx = try XCTUnwrap(eventNames.firstIndex(of: "watch_connected"))
        let escalateIdx = try XCTUnwrap(eventNames.firstIndex(of: "watchdog_escalate"))
        let firstFrameIdx = try XCTUnwrap(eventNames.firstIndex(of: "first_frame"))
        let healthIdx = try XCTUnwrap(eventNames.firstIndex(of: "audio_health"))

        XCTAssertLessThan(startedIdx, connectedIdx, "Buffered `started` telemetry must flush upon WebSocket attachment")
        XCTAssertLessThan(connectedIdx, escalateIdx)
        XCTAssertLessThan(escalateIdx, firstFrameIdx)
        XCTAssertLessThan(firstFrameIdx, healthIdx)

        let initialStarted = parsedEvents[startedIdx]
        XCTAssertEqual(initialStarted.strategy, "sink+vpio")
        XCTAssertTrue(initialStarted.detail.contains("inFmt=1ch/48000Hz"))
        XCTAssertTrue(initialStarted.detail.contains("hwFmt=1ch/48000Hz"))
        XCTAssertTrue(initialStarted.detail.contains("inputs=MicrophoneBuiltIn"))
        XCTAssertTrue(initialStarted.detail.contains("route=MicrophoneBuiltIn->Speaker"))
        XCTAssertTrue(initialStarted.detail.contains("aec=true"))

        let escalateEvent = parsedEvents[escalateIdx]
        XCTAssertEqual(escalateEvent.strategy, "sink+vpio")
        XCTAssertTrue(escalateEvent.detail.contains("next=tap+vpio"))

        let firstFrameEvent = parsedEvents[firstFrameIdx]
        XCTAssertEqual(firstFrameEvent.strategy, "tap+vpio")

        let healthEvent = parsedEvents[healthIdx]
        XCTAssertEqual(healthEvent.strategy, "tap+vpio")
        XCTAssertTrue(healthEvent.detail.contains("frames=150"))
        XCTAssertTrue(healthEvent.detail.contains("muted=false"))
    }

    func testAudioEngineResetsMutedStateOnStopAndStartAndReportsMutedInAudioHealth() async throws {
        let backend = StubWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(backend: backend, watchdogInterval: 5.0)
        let tone = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.4)

        let lock = NSLock()
        var capturedFrames = 0
        var maxCapturedRMS: Float = 0
        var healthDetails: [String] = []
        var activeExpectation: XCTestExpectation?

        engine.onCapturedFrame = { _, rms in
            lock.lock()
            capturedFrames += 1
            if rms > maxCapturedRMS { maxCapturedRMS = rms }
            lock.unlock()
        }
        engine.onTelemetry = { event, _, detail in
            guard event == "audio_health" else { return }
            lock.lock()
            healthDetails.append(detail)
            let exp = activeExpectation
            activeExpectation = nil
            lock.unlock()
            exp?.fulfill()
        }

        // Session 1: mute mid-session -> frames are dropped and audio_health reports muted=true.
        try await engine.start()
        XCTAssertFalse(engine.isMuted)
        engine.isMuted = true
        let mutedHealth = expectation(description: "session 1 muted audio_health")
        lock.withLock { activeExpectation = mutedHealth }
        for _ in 0..<155 {
            backend.emitMonoBuffer(tone)
        }
        await fulfillment(of: [mutedHealth], timeout: 3.0)

        let (session1Frames, session1Health) = lock.withLock { (capturedFrames, healthDetails.last ?? "") }
        XCTAssertEqual(session1Frames, 0, "Muted session must drop captured frames")
        XCTAssertTrue(session1Health.contains("muted=true"), "audio_health should report muted=true: \(session1Health)")
        XCTAssertTrue(session1Health.contains("nonZero=0"))

        engine.stop()
        XCTAssertFalse(engine.isMuted, "stop() must reset audioEngine.isMuted")

        // Even if isMuted was left true prior to start(), start() must reset it and deliver non-zero frames.
        engine.isMuted = true
        try await engine.start()
        defer { engine.stop() }
        XCTAssertFalse(engine.isMuted, "start() must reset stale audioEngine.isMuted")

        let unmutedHealth = expectation(description: "session 2 unmuted audio_health")
        lock.withLock { activeExpectation = unmutedHealth }
        for _ in 0..<155 {
            backend.emitMonoBuffer(tone)
        }
        await fulfillment(of: [unmutedHealth], timeout: 3.0)

        let (session2Frames, session2MaxRMS, session2Health) = lock.withLock {
            (capturedFrames, maxCapturedRMS, healthDetails.last ?? "")
        }
        XCTAssertGreaterThanOrEqual(session2Frames, 150)
        XCTAssertGreaterThan(session2MaxRMS, 0.1)
        XCTAssertTrue(session2Health.contains("muted=false"), "audio_health should report muted=false: \(session2Health)")
        XCTAssertTrue(session2Health.contains("nonZero=150"), "restarted session should record non-zero audio: \(session2Health)")
        XCTAssertFalse(session2Health.contains("maxRMS=0.0000"))
    }

    @MainActor
    func testWatchDuplexControllerResetsAudioEngineMuteAcrossRestart() async throws {
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { _ in throw URLError(.cannotConnectToHost) }
        )

        let backend = StubWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(backend: backend, watchdogInterval: 5.0)
        let controller = WatchDuplexController(audioEngine: engine)
        controller.permissionRequester = { true }
        controller.statusFetcher = {
            CantripDuplexVoiceStatus(enabled: true, configured: true, reachable: true, fallbackToOnDevice: false, model: "cantrip-voice")
        }
        controller.telemetryReporter = { _, _, _, _ in }
        controller.socketConnector = { _, _ in nil }

        let lock = NSLock()
        var healthDetails: [String] = []
        var activeExpectation: XCTestExpectation?
        controller.controlMessageSink = { json in
            guard let parsed = Self.parseTelemetryJSON(json), parsed.event == "audio_health" else { return }
            let exp: XCTestExpectation? = lock.withLock {
                healthDetails.append(parsed.detail)
                let pending = activeExpectation
                activeExpectation = nil
                return pending
            }
            exp?.fulfill()
        }

        let tone = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.4)

        // Session 1: start live, tap mute, verify audio_health shows muted=true & nonZero=0.
        let started1 = await controller.start(client: client) { reason in
            XCTFail("Unexpected fallback: \(reason)")
        }
        XCTAssertTrue(started1)
        controller.toggleMute()
        XCTAssertTrue(controller.isMuted)
        XCTAssertTrue(engine.isMuted)

        let mutedHealth = expectation(description: "controller session 1 muted audio_health")
        lock.withLock { activeExpectation = mutedHealth }
        for _ in 0..<155 {
            backend.emitMonoBuffer(tone)
        }
        await fulfillment(of: [mutedHealth], timeout: 3.0)

        let detail1 = lock.withLock { healthDetails.last ?? "" }
        XCTAssertTrue(detail1.contains("muted=true"), "expected muted=true in \(detail1)")
        XCTAssertTrue(detail1.contains("nonZero=0"), "expected nonZero=0 in \(detail1)")

        // Ending the muted session must unmute both controller and underlying audioEngine.
        controller.stop()
        XCTAssertFalse(controller.isMuted)
        XCTAssertFalse(engine.isMuted)

        // Session 2: restarting must stay unmuted and capture non-zero audio.
        let started2 = await controller.start(client: client) { reason in
            XCTFail("Unexpected fallback: \(reason)")
        }
        defer { controller.stop() }
        XCTAssertTrue(started2)
        XCTAssertFalse(controller.isMuted)
        XCTAssertFalse(engine.isMuted)

        let liveHealth = expectation(description: "controller session 2 unmuted audio_health")
        lock.withLock { activeExpectation = liveHealth }
        for _ in 0..<155 {
            backend.emitMonoBuffer(tone)
        }
        await fulfillment(of: [liveHealth], timeout: 3.0)

        let detail2 = lock.withLock { healthDetails.last ?? "" }
        XCTAssertTrue(detail2.contains("muted=false"), "expected muted=false in \(detail2)")
        XCTAssertTrue(detail2.contains("nonZero=150"), "expected nonZero=150 in \(detail2)")
        XCTAssertFalse(detail2.contains("maxRMS=0.0000"))
    }

    @MainActor
    func testWatchMascotSyncHotLoadsDynamicPackAndSyncedNameOverSignedEndpoints() async throws {
        let customPack = CantripHostMascotSummary(
            id: "ember-owl",
            title: "Ember Owl",
            summary: "Golden cosmic owl with emerald eyes",
            kind: "vector",
            builtIn: false,
            revision: "rev-ember-owl-1",
            aspectMode: "fullscreen",
            sparkX: 0.5,
            sparkY: 0.28,
            palette: CantripHostMascotPalette(
                bgTop: "#33141E", bgBottom: "#000000", primary: "#FFF1E6", secondary: "#E85D3F",
                accent: "#FFB703", eye: "#7BF1A8", cheek: "#FF6B6B", ink: "#240B14"
            ),
            vectorSpec: CantripHostMascotVectorSpec(
                archetype: "owl", earStyle: "tuftedOwl", eyeStyle: "round",
                tailStyle: "wings", markStyle: "starPin", accessory: "crown"
            ),
            availableStates: ["idle", "blink", "listening", "thinking", "speaking", "sleeping"],
            prompt: "golden cosmic owl"
        )
        let catalog = CantripHostMascotCatalog(
            profile: CantripHostMascotProfile(name: "Solis", activeMascotID: "ember-owl", updatedAt: 100, revision: "prof-1"),
            catalogRevision: "cat-1",
            packs: [.lumaSummary, customPack]
        )
        let catalogData = try JSONEncoder().encode(catalog)
        let configJSON = Data("""
        {"home":{"available":true},"internet":null,"mascot":{"name":"Solis","activeMascotID":"ember-owl","revision":"prof-1","catalogRevision":"cat-1"}}
        """.utf8)

        let lock = NSLock()
        var recordedPaths: [String] = []
        var putBodyName: String?
        let client = CantripWatchClient(
            configuration: CantripWatchConfiguration(
                deviceID: deviceID,
                tailnet: try XCTUnwrap(URL(string: "https://mac.example.test")),
                internet: nil,
                serverName: "Mac"
            ),
            signer: SoftwareDeviceSigner(key: key),
            transport: { req in
                let path = req.url?.path ?? ""
                lock.lock()
                recordedPaths.append("\(req.httpMethod ?? "GET") \(path)")
                if req.httpMethod == "PUT", let body = req.httpBody,
                   let obj = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
                    putBodyName = obj["name"] as? String
                }
                lock.unlock()
                let resp = HTTPURLResponse(url: req.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
                if path == "/api/v1/voice/config" { return (configJSON, resp) }
                if path == "/api/v1/voice/mascots" || path == "/api/v1/voice/mascots/profile" { return (catalogData, resp) }
                return (Data("{}".utf8), resp)
            }
        )

        let cfg = try await client.refreshConfig()
        XCTAssertEqual(cfg?.mascot?.name, "Solis")
        XCTAssertEqual(cfg?.mascot?.activeMascotID, "ember-owl")

        let fetched = try await client.fetchMascotCatalog()
        XCTAssertEqual(fetched.profile.name, "Solis")
        XCTAssertTrue(fetched.packs.contains(where: { $0.id == "ember-owl" && $0.vectorSpec?.archetype == "owl" }))

        _ = try await client.updateMascotProfile(name: "Luma", activeMascotID: "luma")
        lock.lock()
        let paths = recordedPaths
        let sentName = putBodyName
        lock.unlock()
        XCTAssertTrue(paths.contains("GET /api/v1/voice/mascots"))
        XCTAssertTrue(paths.contains("PUT /api/v1/voice/mascots/profile"))
        XCTAssertEqual(sentName, "Luma")
        XCTAssertEqual(CantripWatchURL.mascotPackTarget(id: "ember-owl", revision: "rev-1", maxDim: 420),
                       "/api/v1/voice/mascots/ember-owl?maxDim=420&revision=rev-1")
    }

    func testAudioEngineRenewsTN3135NetworkGrantPeriodicallyWithoutRestartingGraph() async throws {
        let backend = StubWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(
            backend: backend,
            watchdogInterval: 5.0,
            sessionRenewalInterval: 0.04
        )
        let lock = NSLock()
        var renewedCount = 0
        let renewed = expectation(description: "TN3135 session_renewed emitted")
        engine.onTelemetry = { event, _, _ in
            guard event == "session_renewed" else { return }
            lock.lock()
            renewedCount += 1
            let shouldFulfill = (renewedCount == 1)
            lock.unlock()
            if shouldFulfill { renewed.fulfill() }
        }

        try await engine.start()
        XCTAssertTrue(backend.events.contains("prefersNoInterruptions:true"))
        XCTAssertEqual(backend.startedStrategies.count, 1)

        await fulfillment(of: [renewed], timeout: 2.0)
        try await Task.sleep(for: .milliseconds(70))

        // Renewal must call activateSessionAsync repeatedly while keeping the single live audio graph intact.
        let activateCalls = backend.events.filter { $0 == "activateAsync" }.count
        XCTAssertGreaterThanOrEqual(activateCalls, 3, "Periodic TN3135 renewal must call activateAsync repeatedly")
        XCTAssertEqual(backend.startedStrategies.count, 1, "TN3135 renewal must not tear down or restart AVAudioEngine")
        XCTAssertTrue(backend.isEngineRunning)

        engine.stop()
        XCTAssertTrue(backend.events.contains("prefersNoInterruptions:false"))
        let activateCountAtStop = backend.events.filter { $0 == "activateAsync" }.count
        try await Task.sleep(for: .milliseconds(90))
        XCTAssertEqual(
            backend.events.filter { $0 == "activateAsync" }.count,
            activateCountAtStop,
            "TN3135 renewal timer must stop after stop()"
        )
    }

    func testAudioEngineRecoversFromNotificationInterruptionWithoutShouldResumeAndAutoProbesDroppedEnded() async throws {
        // Case 1: Notification interruption ends with shouldResume=false -> still recovers immediately.
        let backend = StubWatchAudioBackend()
        let engine = WatchDuplexAudioEngine(
            backend: backend,
            watchdogInterval: 5.0,
            sessionRenewalInterval: 60.0,
            interruptionProbeDelays: [5.0]
        )
        let recovered = expectation(description: "recovers when notification interruption ends with shouldResume=false")
        let lock = NSLock()
        var beganEvents = 0
        engine.onTelemetry = { event, _, detail in
            lock.lock()
            if event == "interrupted" && detail == "began" {
                beganEvents += 1
            }
            let done = (event == "recovered" && detail.contains("reason=interruption_ended"))
            lock.unlock()
            if done { recovered.fulfill() }
        }

        try await engine.start()
        defer { engine.stop() }
        XCTAssertEqual(backend.startedStrategies.count, 1)

        // Duplicate .began events must deduplicate cleanly.
        backend.simulateInterruptionBegan()
        backend.simulateInterruptionBegan()
        backend.simulateInterruptionEnded(shouldResume: false)

        await fulfillment(of: [recovered], timeout: 2.0)
        XCTAssertEqual(lock.withLock { beganEvents }, 1)
        XCTAssertEqual(backend.startedStrategies.count, 2)
        XCTAssertTrue(backend.isEngineRunning)

        // Case 2: Dropped .ended after a brief notification banner -> interruption probe auto-recovers.
        let probeBackend = StubWatchAudioBackend()
        let probeEngine = WatchDuplexAudioEngine(
            backend: probeBackend,
            watchdogInterval: 5.0,
            sessionRenewalInterval: 60.0,
            interruptionProbeDelays: [0.05]
        )
        let probeRecovered = expectation(description: "interruption probe recovers when .ended never arrives")
        probeEngine.onTelemetry = { event, _, detail in
            if event == "recovered" && detail.contains("reason=interruption_probe") {
                probeRecovered.fulfill()
            }
        }
        try await probeEngine.start()
        defer { probeEngine.stop() }

        probeBackend.simulateInterruptionBegan()
        await fulfillment(of: [probeRecovered], timeout: 2.0)
        XCTAssertEqual(probeBackend.startedStrategies.count, 2)
        XCTAssertTrue(probeBackend.isEngineRunning)
    }

    func testAudioEngineAllowsDeepPlaybackQueueAndRejectsBriefChimeBargeIn() async throws {
        let backend = StubWatchAudioBackend()
        backend.holdPlaybackCompletions = true
        let engine = WatchDuplexAudioEngine(
            backend: backend,
            watchdogInterval: 5.0,
            sessionRenewalInterval: 60.0
        )
        try await engine.start()
        defer { engine.stop() }

        // Enqueue 40 consecutive 20 ms playback frames (800 ms, 2x the old 20-buffer ceiling):
        // pre-rolls 4 frames (80 ms) then coalesces 2 frames (40 ms) into 19 smooth chunks with 0 resets.
        let pcmFrame = Data(repeating: 0x10, count: DuplexVoiceAudioPacket.defaultPCM16FrameBytes)
        for _ in 0..<40 {
            engine.enqueuePlayback(pcm16Data: pcmFrame)
        }
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(backend.playbackResetFlags.count, 19, "Expected 1 pre-roll (4-frame) + 18 coalesced (2-frame) chunks")
        XCTAssertEqual(backend.scheduledPlaybackSamples, 40 * 480, "All 40 frames (19,200 samples) must be scheduled without loss")
        XCTAssertTrue(
            backend.playbackResetFlags.allSatisfy { !$0 },
            "Multi-sentence playback buffer must not reset player mid-speech at 20–40 frames"
        )

        // Brief 3-frame (60 ms) ~0.055 RMS chime/bleed must NOT trigger false Watch barge-in,
        // while sustained 5-frame (100 ms) ~0.20 RMS voice DOES trigger barge-in.
        let bargeInFired = expectation(description: "sustained voice triggers barge-in")
        var bargeInCount = 0
        engine.onBargeIn = {
            bargeInCount += 1
            if bargeInCount == 1 { bargeInFired.fulfill() }
        }
        engine.isAssistantSpeaking = true
        let chimeBleed = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.08) // rms ~0.056
        for _ in 0..<4 {
            backend.emitMonoBuffer(chimeBleed)
        }
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertEqual(bargeInCount, 0, "Brief chime/speaker bleed must not interrupt Watch speech")

        let userVoice = try Self.makeMonoFloatBuffer(sampleRate: 24_000, frames: 480, amplitude: 0.28) // rms ~0.198
        for _ in 0..<6 {
            backend.emitMonoBuffer(userVoice)
        }
        await fulfillment(of: [bargeInFired], timeout: 2.0)
        XCTAssertEqual(bargeInCount, 1)
    }
}
