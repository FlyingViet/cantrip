import CryptoKit
import Foundation
import Network

extension SessionTabTests {
    private struct WatchSurfaceTestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func watchSurfaceCheck(_ condition: Bool, _ message: String) throws {
        if !condition { throw WatchSurfaceTestError(message: message) }
    }

    @MainActor
    static func testWatchSurfaces() async throws {
        try testWatchSurfaceSchemaAndGrounding()
        try testWatchSurfaceAutomaticBridges()
        try testDuplexStreamParserWatchTags()
        try await testWatchSurfaceHTTPAndVoiceOnlyScoping()
        try await testWatchSurfaceTurnAndDuplexDelivery()
        print("Watch surfaces: declarative schema, grounding verifier, bridges (approval/question/weather/places/cards), P-256 signed endpoints & :8799 Funnel scoping, turn-based delivery, and duplex WebSocket push passed")
    }

    private static func testWatchSurfaceSchemaAndGrounding() throws {
        // 1. Dynamic surface citing a tool passes when all numbers appear in tool output.
        var reply = """
        Here's your Smart Home dashboard on Watch.
        ```cantrip-watch
        {
          "id": "home-controls",
          "title": "Living Room",
          "kind": "space",
          "symbol": "house.fill",
          "cite": {"tool": "ha_states"},
          "blocks": [
            {"type": "stat", "stats": [{"label": "Temp", "value": "71°F", "symbol": "thermometer"}, {"label": "Humidity", "value": "48%"}]},
            {"type": "toggle", "label": "Floor Lamp", "stateKey": "lamp", "isOn": true, "promptTemplate": "Turn floor lamp {{state}}"},
            {"type": "stepper", "label": "Thermostat", "stateKey": "temp", "numericValue": 71, "minValue": 60, "maxValue": 80, "step": 1, "unit": "°F", "promptTemplate": "Set thermostat to {{value}}°F"},
            {"type": "checklist", "title": "Night Routine", "checklistItems": [{"id": "c1", "stateKey": "lock", "label": "Lock front door", "checked": false}]}
          ]
        }
        ```
        """
        let proposals = WatchSurfaceBlock.extract(from: &reply)
        try watchSurfaceCheck(proposals.count == 1, "extracted 1 cantrip-watch block")
        try watchSurfaceCheck(!reply.contains("cantrip-watch"), "fenced block stripped from visible reply")

        let goodOutputs: [(name: String, output: String)] = [
            ("homelab-ha_states", #"{"temp_f": 71, "humidity": 48, "lamp": "on"}"#),
        ]
        let verified = WatchSurfaceValidator.verified(proposals[0], toolOutputs: goodOutputs)
        try watchSurfaceCheck(verified != nil, "grounded surface verified against cited ha_states tool")
        try watchSurfaceCheck(verified?.blocks.count == 4, "all 4 blocks retained")
        try watchSurfaceCheck(verified?.state?["lamp"] == .bool(true), "initial toggle state populated")
        try watchSurfaceCheck(verified?.state?["temp"] == .number(71), "initial stepper state populated")
        // Prompt templates must be stripped from client-presented payload.
        let presented = try XCTUnwrapCompat(verified?.presented)
        try watchSurfaceCheck(presented.blocks[1].promptTemplate == nil, "promptTemplate stripped from presented surface")

        // 2. Ungrounded invented numbers MUST be rejected.
        let fabricatedOutputs: [(name: String, output: String)] = [
            ("homelab-ha_states", #"{"temp_f": 65, "humidity": 30}"#),
        ]
        try watchSurfaceCheck(
            WatchSurfaceValidator.verified(proposals[0], toolOutputs: fabricatedOutputs) == nil,
            "surface with ungrounded numbers (71, 48) is rejected"
        )

        // 3. Agents cannot forge host-only approval or weather surfaces directly.
        var forged = """
        ```cantrip-watch
        {"title": "Fake Approval", "kind": "approval", "blocks": [{"type": "approval", "requestId": "123"}]}
        ```
        """
        try watchSurfaceCheck(WatchSurfaceBlock.extract(from: &forged).isEmpty, "forged approval surface rejected")

        var forgedWeather = """
        ```cantrip-watch
        {"title": "Fake Weather", "kind": "weather", "blocks": [{"type": "weather"}]}
        ```
        """
        try watchSurfaceCheck(WatchSurfaceBlock.extract(from: &forgedWeather).isEmpty, "forged weather surface rejected")

        // 4. Checklist/choices grounded solely in user prompt (no invented stats) passes cleanly.
        var checklistReply = """
        ```cantrip-watch
        {"title": "Groceries", "kind": "space", "blocks": [{"type": "checklist", "checklistItems": [{"id": "g1", "stateKey": "milk", "label": "Milk", "checked": false}, {"id": "g2", "stateKey": "eggs", "label": "Eggs", "checked": true}]}]}
        ```
        """
        let checklistProposals = WatchSurfaceBlock.extract(from: &checklistReply)
        try watchSurfaceCheck(checklistProposals.count == 1, "extracted checklist block")
        try watchSurfaceCheck(
            WatchSurfaceValidator.verified(checklistProposals[0], toolOutputs: [], userPrompt: "Make a grocery list with milk and eggs") != nil,
            "number-free user checklist verifies cleanly"
        )

        // 5. Visible text helper hides streaming / complete cantrip-watch fences.
        let streamingText = "Here you go.\n```cantrip-watch\n{\"title\":\"Lights\""
        try watchSurfaceCheck(
            CantripHomeProtocol.visibleText(streamingText, streaming: true) == "Here you go.",
            "streaming cantrip-watch fence hidden from chat"
        )
    }

    private static func testWatchSurfaceAutomaticBridges() throws {
        // 1. Approval & Question bridged; Secret excluded!
        let sessionID = UUID()
        let approval = InputRequestSnapshot(
            id: UUID(), kind: .approval, source: "Cantrip policy",
            title: "Run Music playlist update", detail: "Add 2 tracks to Chill Mix",
            expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970
        )
        let approvalSurface = WatchSurfaceBuilder.fromInput(approval, sessionID: sessionID, sessionTitle: "Cantrip Home")
        try watchSurfaceCheck(approvalSurface?.kind == "approval", "approval bridged")
        try watchSurfaceCheck(approvalSurface?.priority == 100, "approval gets top priority")
        try watchSurfaceCheck(approvalSurface?.blocks.first?.type == "approval", "approval block present")
        try watchSurfaceCheck(approvalSurface?.blocks.first?.requestId == approval.id.uuidString, "requestId preserved")

        // A deletion's card has Approve only where the whole list fits.
        for (paths, type) in [(2, "approval"), (60, "text")] {
            let list = (1...paths).map { "/Users/fixture/Library/Caches/folder-\($0) (1 MB)" }.joined(separator: "\n")
            let deletion = InputRequestSnapshot(
                id: UUID(), kind: .approval, source: "Cantrip policy",
                title: "Agent wants to delete \(paths) items", detail: ApprovedDeletion.warning + "\n\n" + list,
                expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970
            )
            let blocks = WatchSurfaceBuilder.fromInput(deletion, sessionID: sessionID)?.blocks
            try watchSurfaceCheck(blocks?.map(\.type) == [type], "a deletion of \(paths) paths shows \(type) on the Watch")
        }

        let question = InputRequestSnapshot(
            id: UUID(), kind: .question, source: "Copilot",
            title: "Which environment?", detail: "Pick where to deploy.",
            choices: ["Staging", "Production"], allowsFreeform: true,
            expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970
        )
        let questionSurface = WatchSurfaceBuilder.fromInput(question, sessionID: sessionID)
        try watchSurfaceCheck(questionSurface?.kind == "question", "question bridged")
        try watchSurfaceCheck(questionSurface?.blocks.last?.type == "choices", "choices block built")
        try watchSurfaceCheck(questionSurface?.blocks.last?.options?.map(\.label) == ["Staging", "Production"], "choices preserved")

        let secret = InputRequestSnapshot(
            id: UUID(), kind: .secret, source: "sudo",
            title: "Enter password", detail: "Admin password",
            expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970
        )
        try watchSurfaceCheck(WatchSurfaceBuilder.fromInput(secret, sessionID: sessionID) == nil, "secret prompts never bridged to Watch")

        // 2. Verified WeatherCard -> Weather WatchSurface
        let weatherCard = WeatherCard(
            place: "Seattle, WA", placeNote: "The Mac's location", unavailable: nil, unit: "F",
            timeZone: "America/Los_Angeles", updatedAt: Date(),
            current: .init(temperature: 58, feelsLike: 55, code: 2, isDay: true, precipitationChance: 20),
            hours: [
                .init(time: Date().addingTimeInterval(3600), temperature: 60, code: 1, isDay: true, precipitationChance: 10),
            ],
            days: [
                .init(date: "2026-12-05", high: 62, low: 48, code: 2, precipitationChance: 25),
            ]
        )
        let weatherSurface = WatchSurfaceBuilder.fromWeather(weatherCard)
        try watchSurfaceCheck(weatherSurface.kind == "weather", "weather surface kind")
        try watchSurfaceCheck(weatherSurface.blocks.first?.weather?.currentTemp == 58, "verified Open-Meteo temp preserved")
        try watchSurfaceCheck(weatherSurface.blocks.first?.weather?.daily.first?.high == 62, "daily high preserved")

        // 3. Verified PlaceCard -> Places WatchSurface
        let placeCard = PlaceCard(
            query: "Coffee nearby",
            regionName: "Seattle, WA",
            centerLatitude: 47.61, centerLongitude: -122.32, latitudeDelta: 0.02, longitudeDelta: 0.02,
            places: [
                PlacePin(id: "p1", name: "Victrola Coffee", latitude: 47.61, longitude: -122.32,
                         category: "Cafe", address: "411 15th Ave E", priceLevel: "$$", isOpenNow: true, hoursSummary: "7 AM–6 PM")
            ],
            attribution: "Apple Maps"
        )
        let placesSurface = WatchSurfaceBuilder.fromPlaces(placeCard)
        try watchSurfaceCheck(placesSurface.kind == "places", "places surface kind")
        try watchSurfaceCheck(placesSurface.blocks.first?.places?.first?.name == "Victrola Coffee", "place name bridged")
        try watchSurfaceCheck(placesSurface.blocks.first?.places?.first?.openNow == true, "openNow bridged")

        // 4. Verified CardDocument -> Card WatchSurface
        var kv = CardDocument.Block(type: "keyValue")
        kv.rows = [.init(key: "Status", value: "Shipped"), .init(key: "ETA", value: "Tomorrow")]
        let cardDoc = CardDocument(
            id: "order-1", type: "custom", accessibilityLabel: "Order 1234",
            source: .init(kind: "tool", name: "mail_search"), blocks: [kv]
        )
        let bridgedCard = WatchSurfaceBuilder.fromCardDocument(cardDoc)
        try watchSurfaceCheck(bridgedCard.kind == "card", "card surface kind")
        try watchSurfaceCheck(bridgedCard.blocks.first?.rows?.count == 2, "keyValue rows bridged")
    }

    private static func testDuplexStreamParserWatchTags() throws {
        var parser = DuplexVoiceStreamParser()
        let raw = #"It is 58 degrees and partly cloudy in Seattle. [[WATCH_WEATHER: Seattle, WA]] [[WATCH_SURFACE: {"title":"Lights","kind":"space","blocks":[{"type":"toggle","label":"Desk","stateKey":"desk","isOn":true}]}]]"#
        var sentences: [String] = []
        var weatherPlaces: [String] = []
        var surfaces: [String] = []
        for ch in raw {
            let out = parser.append(String(ch))
            sentences += out.sentences
            weatherPlaces += out.watchWeatherPlaces
            surfaces += out.watchSurfaces
            try watchSurfaceCheck(!out.visibleTranscript.contains("WATCH_"), "watch control tags never leak into visible speech")
        }
        let tail = parser.finish()
        sentences += tail.sentences
        weatherPlaces += tail.watchWeatherPlaces
        surfaces += tail.watchSurfaces

        try watchSurfaceCheck(sentences == ["It is 58 degrees and partly cloudy in Seattle."], "clean spoken sentence: \(sentences)")
        try watchSurfaceCheck(weatherPlaces == ["Seattle, WA"], "extracted WATCH_WEATHER place: \(weatherPlaces)")
        try watchSurfaceCheck(surfaces.count == 1 && surfaces[0].contains("\"Desk\""), "extracted nested JSON WATCH_SURFACE: \(surfaces)")
    }

    @MainActor
    private static func testWatchSurfaceHTTPAndVoiceOnlyScoping() async throws {
        WatchSurfaceStore.shared.resetForTests()
        defer { WatchSurfaceStore.shared.resetForTests() }

        let folder = FileManager.default.temporaryDirectory.appendingPathComponent("watch-surface-api-\(UUID())")
        defer { try? FileManager.default.removeItem(at: folder) }
        let registry = WatchDeviceRegistry(file: folder.appendingPathComponent("watch-devices.json"))
        let key = P256.Signing.PrivateKey()
        let device = try registry.register(
            name: "Apple Watch Ultra",
            publicKey: key.publicKey.x963Representation.base64EncodedString()
        ).device

        let manager = SessionManager()
        let home = ChatSession(id: ChatSession.cantripHomeID)
        home.isStreaming = true
        manager.sessions = [home]

        let server = RemoteControlServer(
            manager: manager,
            watchDevices: registry,
            encodingQueue: DispatchQueue(label: "cantrip.test.watch-surfaces"),
            requestLog: { _ in }
        )
        let mainPort = Int.random(in: 22_000...43_000)
        let voicePort = mainPort + 1
        let token = UUID().uuidString
        server.start(port: mainPort, token: token)
        try server.startVoiceListener(port: voicePort)
        defer { server.stop(); server.stopVoiceListener() }

        var submittedPrompts: [String] = []
        server.voiceTurns.home = { home }
        server.voiceTurns.submit = { session, text in
            submittedPrompts.append(text)
            session.messages.append(ChatMessage(role: .user, text: text))
        }

        // Seed a live approval input + a secret input on Home.
        var approvalAnswer: InputRequestAnswer?
        let approvalReq = BackendInputRequest(
            kind: .approval, source: "Cantrip policy",
            title: "Run Music action", detail: "Add song to Driving Mix",
            lifetime: 300
        ) { answer in approvalAnswer = answer }
        home.receiveInput(approvalReq)

        let secretReq = BackendInputRequest(
            kind: .secret, source: "sudo",
            title: "Password", detail: "Admin password",
            lifetime: 300
        ) { _ in }
        home.receiveInput(secretReq)

        // Seed an interactive Smart Home Watch Micro-Space.
        var spaceBlockToggle = WatchSurface.Block(type: "toggle")
        spaceBlockToggle.id = "t1"
        spaceBlockToggle.label = "Office Lamp"
        spaceBlockToggle.stateKey = "lamp"
        spaceBlockToggle.isOn = false
        spaceBlockToggle.actionId = "toggle-lamp"
        spaceBlockToggle.promptTemplate = "Turn office lamp {{state}}."
        var spaceBlockStepper = WatchSurface.Block(type: "stepper")
        spaceBlockStepper.id = "s1"
        spaceBlockStepper.label = "Thermostat"
        spaceBlockStepper.stateKey = "temp"
        spaceBlockStepper.numericValue = 70
        spaceBlockStepper.minValue = 62
        spaceBlockStepper.maxValue = 78
        spaceBlockStepper.step = 1
        spaceBlockStepper.unit = "°F"
        spaceBlockStepper.actionId = "step-temp"
        spaceBlockStepper.promptTemplate = "Set thermostat to {{value}}°F."
        WatchSurfaceStore.shared.publish(
            WatchSurface(
                id: "smart-home", kind: "space", title: "Smart Home", symbol: "house.fill",
                blocks: [spaceBlockToggle, spaceBlockStepper],
                state: ["lamp": .bool(false), "temp": .number(70)]
            )
        )

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        let client = URLSession(configuration: config)
        defer { client.invalidateAndCancel() }
        try await Task.sleep(nanoseconds: 250_000_000)

        func call(
            port: Int, method: String, target: String, json: Any? = nil,
            useToken: Bool = false, signed: Bool = false, fixedHeaders: [String: String]? = nil
        ) async throws -> (Int, [String: Any], [String: String]) {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(target)")!)
            request.httpMethod = method
            let body = try json.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            if json != nil {
                request.httpBody = body
                request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            }
            if useToken { request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }
            let headers = fixedHeaders ?? (signed ? deviceHeaders(method: method, target: target, body: body, key: key, device: device.id.uuidString) : [:])
            for (k, v) in headers { request.setValue(v, forHTTPHeaderField: k) }
            let (data, resp) = try await client.data(for: request)
            return ((resp as! HTTPURLResponse).statusCode,
                    (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:], headers)
        }

        // 1. Voice-only :8799 listener rejects pairing token (401) and admin routes (404).
        let (tokOnFunnel, _, _) = try await call(port: voicePort, method: "GET", target: "/api/v1/voice/surfaces", useToken: true)
        try watchSurfaceCheck(tokOnFunnel == 401, "pairing token rejected on :8799 voice-only listener")
        let (adminOnFunnel, _, _) = try await call(port: voicePort, method: "GET", target: "/api/v1/policy", signed: true)
        try watchSurfaceCheck(adminOnFunnel == 404, "admin route /api/v1/policy returns 404 on :8799")
        let (duplexCfgOnFunnel, _, _) = try await call(port: voicePort, method: "POST", target: "/api/v1/voice/duplex/config", json: ["enabled": false], signed: true)
        try watchSurfaceCheck(duplexCfgOnFunnel == 404, "duplex config mutation returns 404 on :8799")

        // 2. Signed GET /api/v1/voice/surfaces works on :8799, includes approval + smart-home, excludes secret!
        let (sStatus, sBody, sHeaders) = try await call(port: voicePort, method: "GET", target: "/api/v1/voice/surfaces", signed: true)
        try watchSurfaceCheck(sStatus == 200, "signed GET /api/v1/voice/surfaces succeeded on :8799: \(sStatus)")
        let surfacesList = sBody["surfaces"] as? [[String: Any]] ?? []
        let ids = surfacesList.compactMap { $0["id"] as? String }
        try watchSurfaceCheck(ids.contains("input-\(approvalReq.snapshot.id.uuidString)"), "approval surface listed")
        try watchSurfaceCheck(ids.contains("smart-home"), "smart-home surface listed")
        try watchSurfaceCheck(!ids.contains("input-\(secretReq.snapshot.id.uuidString)"), "secret prompt excluded from Watch surfaces")

        // Replay protection on /api/v1/voice/surfaces
        let (replayed, _, _) = try await call(port: voicePort, method: "GET", target: "/api/v1/voice/surfaces", fixedHeaders: sHeaders)
        try watchSurfaceCheck(replayed == 401, "replayed signature rejected with 401")

        // 3. Secret input response via Watch endpoint is strictly forbidden (403).
        let (secretResp, _, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/inputs/\(secretReq.snapshot.id.uuidString)",
            json: ["decision": "submit", "text": "hunter2"], signed: true
        )
        try watchSurfaceCheck(secretResp == 403, "secret input rejected with 403 on Watch endpoint (got \(secretResp))")

        // 4. Signed Approve over :8799 resolves live BackendInputRequest and prevents double-submit (409).
        let (approveStatus, approveBody, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/inputs/\(approvalReq.snapshot.id.uuidString)",
            json: ["decision": "approve"], signed: true
        )
        try watchSurfaceCheck(approveStatus == 200 && (approveBody["accepted"] as? Bool) == true && (approveBody["status"] as? String) == "approved",
                              "signed approval accepted: \(approveStatus) \(approveBody)")
        try watchSurfaceCheck(approvalAnswer?.decision == .approve, "BackendInputRequest received .approve")

        let (doubleSubmit, _, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/inputs/\(approvalReq.snapshot.id.uuidString)",
            json: ["decision": "approve"], signed: true
        )
        try watchSurfaceCheck(doubleSubmit == 409, "stale/already-approved request returns 409 Conflict (got \(doubleSubmit))")

        // 5. Signed interactive Toggle + Stepper actions on /api/v1/voice/surfaces/smart-home/action.
        let (toggleStatus, toggleBody, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/surfaces/smart-home/action",
            json: ["actionId": "toggle-lamp", "stateKey": "lamp", "value": true], signed: true
        )
        try watchSurfaceCheck(toggleStatus == 200 && (toggleBody["ok"] as? Bool) == true, "toggle action succeeded: \(toggleBody)")
        try watchSurfaceCheck(submittedPrompts.last == "Turn office lamp on.", "toggle dispatched templated prompt: \(submittedPrompts)")
        try watchSurfaceCheck(toggleBody["turn"] != nil, "toggle returned follow-up turn")

        // Stepper clamps out-of-range value (95 -> 78) and updates state.
        let (stepStatus, stepBody, _) = try await call(
            port: mainPort, method: "POST",
            target: "/api/v1/voice/surfaces/smart-home/action",
            json: ["actionId": "step-temp", "stateKey": "temp", "value": 95], signed: true
        )
        try watchSurfaceCheck(stepStatus == 200 && (stepBody["ok"] as? Bool) == true, "stepper action succeeded")
        try watchSurfaceCheck(submittedPrompts.last == "Set thermostat to 78°F.", "stepper clamped to max 78: \(submittedPrompts)")

        // 6. Watch Surfaces response carries real live tab counts for Watch Face Mode.
        try watchSurfaceCheck(sBody["workingTabCount"] is Int, "GET /api/v1/voice/surfaces includes workingTabCount")
        try watchSurfaceCheck(sBody["totalTabCount"] is Int, "GET /api/v1/voice/surfaces includes totalTabCount")

        // 7. Signed POST /api/v1/voice/duplex/telemetry works on both :8799 voice-only & main, rejects unsigned/bad payloads.
        let (telUnauth, _, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/duplex/telemetry",
            json: ["event": "fallback", "reason": "test"], signed: false
        )
        try watchSurfaceCheck(telUnauth == 401, "unsigned telemetry rejected with 401 on :8799 (got \(telUnauth))")

        let (telBad, _, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/duplex/telemetry",
            json: ["reason": "missing event"], signed: true
        )
        try watchSurfaceCheck(telBad == 400, "telemetry missing event rejected with 400 (got \(telBad))")

        let (telOK, telBody, _) = try await call(
            port: voicePort, method: "POST",
            target: "/api/v1/voice/duplex/telemetry",
            json: ["event": "duplex_fallback", "route": "internet", "reason": "Studio duplex offline", "detail": "HTTP 503"],
            signed: true
        )
        try watchSurfaceCheck(telOK == 200 && (telBody["ok"] as? Bool) == true, "signed telemetry accepted on :8799: \(telOK) \(telBody)")

        let (telMainOK, telMainBody, _) = try await call(
            port: mainPort, method: "POST",
            target: "/api/v1/voice/duplex/telemetry",
            json: ["event": "duplex_started", "route": "tailnet", "audioRoute": "Speaker"],
            signed: true
        )
        try watchSurfaceCheck(telMainOK == 200 && (telMainBody["ok"] as? Bool) == true, "signed telemetry accepted on main: \(telMainOK)")
    }

    @MainActor
    private static func testWatchSurfaceTurnAndDuplexDelivery() async throws {
        WatchSurfaceStore.shared.resetForTests()
        defer { WatchSurfaceStore.shared.resetForTests() }

        // 1. Turn-based delivery includes pending mid-turn approval and finished weather card.
        let home = ChatSession(id: ChatSession.cantripHomeID)
        home.isStreaming = true
        let turns = VoiceTurns()
        turns.home = { home }
        turns.submit = { session, text in session.messages.append(ChatMessage(role: .user, text: text)) }

        let started = try turns.start("Check Seattle weather and run update")
        let req = BackendInputRequest(kind: .approval, source: "Policy", title: "Approve update", detail: "brew upgrade") { _ in }
        home.receiveInput(req)

        let midTurn = try XCTUnwrapCompat(turns.refresh(started.id))
        try watchSurfaceCheck(midTurn.status == .thinking, "mid-turn still thinking")
        try watchSurfaceCheck(midTurn.surfaces.contains(where: { $0.kind == "approval" }), "mid-turn VoiceTurn includes live approval surface")

        try home.respondToInput(id: req.snapshot.id, answer: .init(decision: .approve))
        var assistantMsg = ChatMessage(role: .assistant, text: "Seattle is 58°F and partly cloudy.")
        assistantMsg.weatherCard = WeatherCard(
            place: "Seattle, WA", unit: "F", updatedAt: Date(),
            current: .init(temperature: 58, code: 2, isDay: true),
            hours: [], days: [.init(date: "2026-12-05", high: 62, low: 48, code: 2)]
        )
        home.messages.append(assistantMsg)
        home.isStreaming = false

        let doneTurn = try XCTUnwrapCompat(turns.refresh(started.id))
        try watchSurfaceCheck(doneTurn.status == .done, "turn finished")
        try watchSurfaceCheck(doneTurn.surfaces.contains(where: { $0.kind == "weather" }), "finished VoiceTurn includes verified weather surface")
        let turnSurfacesJSON = doneTurn.json["surfaces"] as? [[String: Any]]
        try watchSurfaceCheck(turnSurfacesJSON?.isEmpty == false, "VoiceTurn.json serializes surfaces array")

        // 2. Live subscriber receives watch.surface + watch.surface.state broadcasts (same hook DuplexVoiceRelaySession uses).
        final class EventSink: @unchecked Sendable {
            let lock = NSLock()
            var upserts: [String] = []
            var states: [(String, String)] = []
        }
        let sink = EventSink()
        let subID = WatchSurfaceStore.shared.subscribe { event in
            sink.lock.withLock {
                switch event {
                case .upsert(let s): sink.upserts.append(s.id)
                case .state(let id, let status, _): sink.states.append((id, status))
                case .remove: break
                }
            }
        }
        defer { WatchSurfaceStore.shared.unsubscribe(subID) }

        let liveReq = InputRequestSnapshot(
            id: UUID(), kind: .approval, source: "Policy", title: "Deploy?", detail: "git push",
            expiresAt: Date().addingTimeInterval(300).timeIntervalSince1970
        )
        WatchSurfaceStore.shared.publishInput(liveReq, sessionID: home.id)
        WatchSurfaceStore.shared.markInputResolved(requestID: liveReq.id, status: "denied", detail: "Denied on Watch")
        let expectedID = WatchSurfaceBuilder.inputSurfaceID(for: liveReq.id)
        try watchSurfaceCheck(sink.upserts.contains(expectedID), "subscriber received live approval upsert")
        try watchSurfaceCheck(sink.states.contains(where: { $0.0 == expectedID && $0.1 == "denied" }), "subscriber received live denied state sync")

        // 3. Republishing a 10-minute cached WeatherCard monotonically advances surface.updatedAt,
        //    preserves forecast source.updatedAt, and promotes the re-requested city back to the top.
        let cachedForecastTime = Date(timeIntervalSince1970: 1_796_594_000)
        let portlandCard = WeatherCard(
            place: "Portland, OR", unit: "F", updatedAt: cachedForecastTime,
            current: .init(temperature: 56, code: 0, isDay: true),
            hours: [], days: [.init(date: "2026-12-06", high: 56, low: 40, code: 0)]
        )
        let denverCard = WeatherCard(
            place: "Denver, CO", unit: "F", updatedAt: cachedForecastTime.addingTimeInterval(30),
            current: .init(temperature: 53, code: 2, isDay: true),
            hours: [], days: [.init(date: "2026-12-06", high: 54, low: 46, code: 2)]
        )
        WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromWeather(portlandCard))
        let firstPortland = try XCTUnwrapCompat(WatchSurfaceStore.shared.surface(id: "weather-portland,-or"))
        let expectedForecastISO = WatchSurfaceBuilder.isoFormatter.string(from: cachedForecastTime)
        try watchSurfaceCheck(firstPortland.source?.updatedAt == expectedForecastISO, "source.updatedAt preserves Open-Meteo fetch time")

        WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromWeather(denverCard))
        WatchSurfaceStore.shared.publish(WatchSurfaceBuilder.fromWeather(portlandCard))
        let secondPortland = try XCTUnwrapCompat(WatchSurfaceStore.shared.surface(id: "weather-portland,-or"))
        try watchSurfaceCheck((secondPortland.updatedAt ?? "") > (firstPortland.updatedAt ?? ""),
                              "republishing cached weather advances surface.updatedAt monotonically")
        let weatherOrder = WatchSurfaceStore.shared.snapshot().filter { $0.kind == "weather" }.map(\.id)
        try watchSurfaceCheck(weatherOrder.first == "weather-portland,-or",
                              "re-requested cached city promotes ahead of earlier city: \(weatherOrder)")

        // 4. Watch weather fallback bridge extracts places from `cantrip weather` tool output and repeat replies.
        let summaryOutput = portlandCard.textSummary
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.extractPlace(fromToolOutputs: [("bash", summaryOutput)]) == "Portland, OR",
            "extracts city from cantrip weather textSummary"
        )
        let localCard = WeatherCard(
            place: "Portland, OR", placeNote: "The Mac's location", unit: "F", updatedAt: cachedForecastTime,
            current: .init(temperature: 56, code: 0, isDay: true), hours: [], days: []
        )
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.extractPlace(fromToolOutputs: [("bash", localCard.textSummary)]) == "Portland, OR",
            "strips parenthetical location note from cantrip weather textSummary"
        )
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.extractPlace(fromToolOutputs: [("bash", "Weather for The Mac's location, from Open-Meteo, updated now:")]) == "",
            "normalizes generic Mac location label to empty local place"
        )
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.extractPlace(fromToolOutputs: [("personal-calendar_events", #"{"events":[]}"#)]) == nil,
            "ignores non-weather tool outputs"
        )
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.fallbackPlace(
                utterance: "Can you show me the weather today?",
                reply: "It's 56 degrees in Portland right now, high of 56 and low of 40.",
                lastPlace: "Portland, OR"
            ) == "Portland, OR",
            "repeat weather ask reuses matching last city"
        )
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.fallbackPlace(
                utterance: "What's the weather in Seattle today?",
                reply: "It's 50 degrees and rainy in Seattle.",
                lastPlace: "Portland, OR"
            ) == "Seattle",
            "explicit new city overrides previous weather city"
        )
        try watchSurfaceCheck(
            DuplexVoiceWeatherBridge.fallbackPlace(
                utterance: "Why didn't the weather card show up?",
                reply: "It's 56 degrees right now.",
                lastPlace: "Portland, OR"
            ) == nil,
            "meta troubleshooting questions do not trigger fallback weather card"
        )
    }

    private static func XCTUnwrapCompat<T>(_ value: T?) throws -> T {
        guard let value else { throw WatchSurfaceTestError(message: "Unexpected nil value") }
        return value
    }
}
