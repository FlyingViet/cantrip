import Foundation

extension SessionTabTests {
    private struct SpaceTestError: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    private static func check(_ condition: Bool, _ message: String) throws {
        if !condition { throw SpaceTestError(message: message) }
    }

    @MainActor
    static func testHomeSpacesAndSuggestions() async throws {
        try await testHomeSpaces()
        try testHomeSuggestions()
        print("Spaces & Proactive Suggestions tests passed")
    }

    // MARK: - Spaces

    @MainActor
    private static func testHomeSpaces() async throws {
        let spaces = HomeSpaces.shared
        let saved = (spaces.tasks, spaces.servers, spaces.callTool, spaces.policy, spaces.privateServers)
        defer {
            (spaces.tasks, spaces.servers, spaces.callTool, spaces.policy, spaces.privateServers) = saved
            spaces.reset()
        }
        let tasks = viewTestTasks()
        spaces.reset(loading: true)
        spaces.tasks = { tasks }
        spaces.servers = { [
            MCPServer(name: "homelab", command: "relay"),
            MCPServer(name: "personal", command: "relay"),
            MCPServer(name: "bitwarden", command: "relay"),
        ] }
        spaces.policy = { _, tool in tool == "denied_status" ? "denied by test policy" : nil }
        spaces.privateServers = { ["personal"] }
        spaces.callTool = { call in
            if call.name == "homelab_status" { return #"{"nas":{"ok":true,"documents":42}}"# }
            return #"{"ok":true}"#
        }

        // 1. Protocol extraction strips cantrip-space from visible text.
        var reply = """
        Built your checklist Space!
        ```cantrip-space
        {"id":null,"name":"Packing","icon":"suitcase","accent":"#4C9DFF","html":"<div id=\\"app\\"></div>","js":"cantrip.state.get()","initialState":{"items":["Passport"]}}
        ```
        """
        let extracted = CantripHomeProtocol.extractBlocks(from: &reply)
        try check(extracted.count == 1 && extracted[0].kind == .space, "cantrip-space block extracted")
        try check(reply.trimmingCharacters(in: .whitespacesAndNewlines) == "Built your checklist Space!", "block stripped")

        // 2. Create Space with data source + confirmation-gated action.
        let createProposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {
          "id": null,
          "name": "Trip Planner",
          "subtitle": "Tokyo & Kyoto",
          "icon": "airplane",
          "accent": "#4C9DFF",
          "pinned": true,
          "html": "<main><h1>Trip</h1></main>",
          "css": "h1 { font-size: 20px; }",
          "js": "console.log(cantrip.state.get());",
          "initialState": {"checked": ["Passport"], "budget": 2400},
          "data": {
            "jobs": {"records": "\(interviewsID.uuidString)"},
            "lab": {"tool": {"server": "homelab", "name": "homelab_status", "arguments": {}}}
          },
          "actions": [
            {"id": "replan", "kind": "ask", "label": "Re-plan for rain", "prompt": "Re-plan day 3 for rain"},
            {"id": "docs", "kind": "open", "label": "Open docs", "url": "https://example.com/trip"}
          ]
        }
        """)
        let created = try spaces.apply(createProposal, activities: [], allowCodeEdit: true)
        guard let space = created.space else { throw SpaceTestError(message: "Space should have been created") }
        let initialBundleRev = space.bundle.revision
        let initialStateRev = space.stateRevision
        try check(space.name == "Trip Planner", "Space name stored")
        try check(space.pinned == true, "Space pinned")
        try check(spaces.all.count == 1, "Space listed")

        // 3. Background runs CANNOT create or modify Space code, CAN patch state.
        let bgCodeProposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"id":"\(space.id.uuidString)","name":"Hacked","html":"<script>evil()</script>"}
        """)
        do {
            _ = try spaces.apply(bgCodeProposal, activities: [], allowCodeEdit: false)
            throw SpaceTestError(message: "Background run should not be allowed to modify Space HTML/JS")
        } catch let err as CantripHomeError {
            try check(err.status == 403, "Background code edit rejected with 403")
        }

        let bgStatePatch = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"id":"\(space.id.uuidString)","statePatch":{"flightStatus":"On time","budget":2600}}
        """)
        let patched = try spaces.apply(bgStatePatch, activities: [], allowCodeEdit: false)
        guard let afterBg = patched.space else { throw SpaceTestError(message: "State patch should succeed") }
        try check(afterBg.bundle.revision == initialBundleRev, "State patch preserves bundleRevision")
        try check(afterBg.stateRevision != initialStateRev, "State patch advances stateRevision")
        try check(afterBg.state["flightStatus"] == .string("On time"), "State patch added key")
        try check(afterBg.state["checked"] == .array([.string("Passport")]), "State patch kept untouched keys")

        // 4. Client state updates honor optimistic concurrency (409 on stale revision).
        do {
            _ = try spaces.updateState(
                id: space.id, patch: ["budget": .number(2700)], replace: nil,
                expectedRevision: initialStateRev.uuidString
            )
            throw SpaceTestError(message: "Stale stateRevision must fail with 409")
        } catch let err as CantripHomeError {
            try check(err.status == 409, "Stale stateRevision returns 409")
        }
        let userUpdated = try spaces.updateState(
            id: space.id, patch: ["budget": .number(2700), "flightStatus": .null], replace: nil,
            expectedRevision: afterBg.stateRevision.uuidString
        )
        try check(userUpdated.state["budget"] == .number(2700), "User patch saved")
        try check(userUpdated.state["flightStatus"] == nil, "Null patch deletes key")

        // 5. Updating Space bundle bumps bundleRevision for hot-reload while preserving state.
        let editBundle = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"id":"\(space.id.uuidString)","name":"Trip Planner","html":"<main><h1>Trip v2</h1></main>"}
        """)
        let edited = try spaces.apply(editBundle, activities: [], allowCodeEdit: true)
        guard let v2 = edited.space else { throw SpaceTestError(message: "Bundle edit should succeed") }
        try check(v2.bundle.revision != initialBundleRev, "Bundle edit bumps bundleRevision")
        try check(v2.state["budget"] == .number(2700), "Bundle edit preserves user state")

        // 6. Security guards: blocked server, write tool, private URL refused.
        let badServer = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"name":"Bad","html":"<div>x</div>","data":{"vault":{"tool":{"server":"bitwarden","name":"get_item"}}}}
        """)
        do {
            _ = try spaces.apply(badServer, activities: [], allowCodeEdit: true)
            throw SpaceTestError(message: "Blocked server must be rejected")
        } catch let err as CantripHomeError {
            try check(err.status == 422, "Blocked server rejected with 422")
        }

        let badURL = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"name":"Local","html":"<div>x</div>","actions":[{"id":"x","kind":"open","label":"Local","url":"http://127.0.0.1:8080/"}]}
        """)
        do {
            _ = try spaces.apply(badURL, activities: [], allowCodeEdit: true)
            throw SpaceTestError(message: "Loopback open URL must be rejected")
        } catch let err as CantripHomeError {
            try check(err.status == 422, "Private URL rejected with 422")
        }

        // 7. Read-only data refresh & confirmation-gated action (428 -> confirmed).
        await spaces.refresh(space.id)
        let detail = try spaces.detail(space.id)
        let dataMap = detail["data"] as? [String: Any]
        try check(dataMap?["jobs"] != nil, "Workspace records data included")

        // 7b. Compact data resolution omits duplicate `rows` only for single-object tool outputs.
        spaces.callTool = { call in
            switch call.name {
            case "single_obj": return #"{"summary":"ok","count":3,"nested":{"a":1}}"#
            case "obj_of_objs": return #"{"svcA":{"up":true},"svcB":{"up":false}}"#
            case "list_objs": return #"[{"id":1},{"id":2}]"#
            default: return #"{"ok":true}"#
            }
        }
        let compactProposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {
          "id": null,
          "name": "Data Shapes",
          "html": "<div>shapes</div>",
          "data": {
            "single": {"tool": {"server": "homelab", "name": "single_obj", "arguments": {}}},
            "map": {"tool": {"server": "homelab", "name": "obj_of_objs", "arguments": {}}},
            "arr": {"tool": {"server": "homelab", "name": "list_objs", "arguments": {}}},
            "sub": {"tool": {"server": "homelab", "name": "single_obj", "arguments": {}}, "path": "nested"},
            "recs": {"records": "\(interviewsID.uuidString)"}
          }
        }
        """)
        let shapeSaved = try spaces.apply(compactProposal, activities: [], allowCodeEdit: true)
        let shapeID = shapeSaved.space!.id
        await spaces.refresh(shapeID)
        let legacyData = (try spaces.detail(shapeID, compactData: false)["data"] as? [String: [String: Any]]) ?? [:]
        let compactData = (try spaces.detail(shapeID, compactData: true)["data"] as? [String: [String: Any]]) ?? [:]
        try check(legacyData["single"]?["rows"] != nil && legacyData["single"]?["root"] != nil,
                  "Legacy payload keeps both rows and root for backward compatibility")
        try check(compactData["single"]?["rows"] == nil && compactData["single"]?["root"] != nil,
                  "Compact payload omits duplicate rows for single-object tool output")
        try check(compactData["map"]?["rows"] != nil && compactData["map"]?["root"] != nil,
                  "Compact payload preserves rows for object-of-objects output")
        try check(compactData["arr"]?["rows"] != nil && compactData["arr"]?["root"] != nil,
                  "Compact payload preserves rows for array output")
        try check(compactData["sub"]?["rows"] != nil && compactData["sub"]?["root"] != nil,
                  "Compact payload preserves rows when path narrows root")
        try check(compactData["recs"]?["rows"] != nil,
                  "Compact payload preserves rows for workspace records")
        try spaces.delete(shapeID)

        do {
            _ = try spaces.action(spaceID: space.id, actionID: "replan", confirmed: false)
            throw SpaceTestError(message: "Unconfirmed action must throw ConfirmationRequired")
        } catch is HomeSpaces.ConfirmationRequired {
            // Expected
        }
        let confirmed = try spaces.action(spaceID: space.id, actionID: "replan", confirmed: true)
        try check(confirmed.action.kind == "ask", "Confirmed action returned")

        // 8. Private server marks Space private.
        let privateProposal = try CantripHomeProtocol.decode(HomeSpaceProposal.self, from: """
        {"name":"Mail Board","html":"<div>mail</div>","data":{"m":{"tool":{"server":"personal","name":"mail_search","arguments":{}}}}}
        """)
        let privateSaved = try spaces.apply(privateProposal, activities: [], allowCodeEdit: true)
        try check(spaces.summary(privateSaved.space!).private == true, "Personal server marks Space private")

        // 9. Delete removes Space.
        try spaces.delete(space.id)
        try check(spaces.find(space.id) == nil, "Deleted Space removed")
    }

    // MARK: - Proactive Suggestions

    @MainActor
    private static func testHomeSuggestions() throws {
        let store = HomeSuggestions.shared
        let saved = (store.tasks, store.spaces, store.onHighUrgencyPush)
        defer {
            (store.tasks, store.spaces, store.onHighUrgencyPush) = saved
            store.reset()
            _ = try? store.updateConfig(.init(
                enabled: false, intervalMinutes: nil, quietHoursStart: nil, quietHoursEnd: nil,
                dailyPushLimit: nil, focusGoals: nil, model: nil, clearModel: nil
            ))
        }
        let tasks = viewTestTasks()
        store.reset(loading: true)
        store.tasks = { tasks }
        store.spaces = { [] }

        var pushes: [(String, String)] = []
        store.onHighUrgencyPush = { title, body in pushes.append((title, body)) }

        // Configure daytime calendar (14:00 local) with quiet hours 22..8 and daily cap 1.
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let daytime = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 14, minute: 0))!
        let nighttime = cal.date(from: DateComponents(year: 2026, month: 12, day: 5, hour: 23, minute: 30))!

        _ = try store.updateConfig(.init(
            enabled: true, intervalMinutes: 30, quietHoursStart: 22, quietHoursEnd: 8,
            dailyPushLimit: 1, focusGoals: ["Travel prep", "Bills"], model: "fast", clearModel: nil
        ))
        try check(store.isInQuietHours(now: nighttime, calendar: cal) == true, "23:30 is in quiet hours")
        try check(store.isInQuietHours(now: daytime, calendar: cal) == false, "14:00 is outside quiet hours")
        try check(store.isScoutDue(now: daytime, calendar: cal) == true, "Enabled Scout due during daytime")
        try check(store.isScoutDue(now: nighttime, calendar: cal) == false, "Scout paused during quiet hours")

        // 1. Protocol extraction strips cantrip-suggestion.
        var reply = """
        Checked your schedule.
        ```cantrip-suggestion
        {"topicKey":"flight-clash","category":"travel","title":"Flight overlaps 3 PM sync","summary":"Your flight lands at 2:45 PM while Team Sync starts at 3:00 PM.","whyNow":"Flight confirmation arrived.","urgency":"high","private":true,"action":{"kind":"ask","label":"Draft reschedule","prompt":"Draft a message to move Thursday 3 PM sync."}}
        ```
        """
        let blocks = CantripHomeProtocol.extractBlocks(from: &reply)
        try check(blocks.count == 1 && blocks[0].kind == .suggestion, "cantrip-suggestion extracted")

        // 2. High-urgency private suggestion triggers redacted APNs push (never leaks mail/flight text).
        let p1 = try CantripHomeProtocol.decode(HomeSuggestionProposal.self, from: blocks[0].payload)
        let r1 = try store.apply(p1, now: daytime, calendar: cal)
        guard let s1 = r1.suggestion else { throw SpaceTestError(message: "Suggestion should save") }
        try check(pushes.count == 1, "High-urgency suggestion pushed once")
        try check(!pushes[0].1.contains("Team Sync"), "Private suggestion redacts APNs body")

        // 3. Second high-urgency suggestion same day respects dailyPushLimit == 1.
        let p2 = try CantripHomeProtocol.decode(HomeSuggestionProposal.self, from: """
        {"topicKey":"bill-due","category":"finance","title":"Electric bill due tomorrow","summary":"$84 due Dec 6.","urgency":"high","private":false,"action":{"kind":"ask","label":"Review bill","prompt":"Review electric bill"}}
        """)
        let r2 = try store.apply(p2, now: daytime, calendar: cal)
        try check(r2.suggestion != nil, "Second suggestion saved")
        try check(pushes.count == 1, "Daily push cap honored")

        // 4. Deduplication updates active suggestion with same topicKey in place.
        let p1Update = try CantripHomeProtocol.decode(HomeSuggestionProposal.self, from: """
        {"topicKey":"flight-clash","category":"travel","title":"Flight delayed — overlaps sync","summary":"Updated ETA 3:10 PM.","urgency":"high","private":true,"action":{"kind":"ask","label":"Draft reschedule","prompt":"Draft a message."}}
        """)
        let r1Updated = try store.apply(p1Update, now: daytime.addingTimeInterval(600), calendar: cal)
        try check(r1Updated.suggestion?.id == s1.id, "Same topicKey updates in place")
        try check(store.activeSuggestions(now: daytime.addingTimeInterval(600)).count == 2, "No duplicate created")

        // 5. Snooze hides until due, then re-awakens.
        let wakeAt = daytime.addingTimeInterval(7200)
        _ = try store.snooze(s1.id, until: wakeAt, now: daytime.addingTimeInterval(600))
        try check(store.activeSuggestions(now: daytime.addingTimeInterval(3600)).count == 1, "Snoozed item hidden")
        try check(store.activeSuggestions(now: wakeAt.addingTimeInterval(60)).count == 2, "Snoozed item re-awakens")

        // 6. Dismiss with muteTopic suppresses future suggestions on that topic until unmuted.
        _ = try store.dismiss(s1.id, muteTopic: true, now: wakeAt.addingTimeInterval(120))
        let blocked = try store.apply(p1, now: wakeAt.addingTimeInterval(180), calendar: cal)
        try check(blocked.suppressed == true && blocked.suggestion == nil, "Muted topic skipped")
        try store.unmuteTopic("flight-clash")
        let allowedAgain = try store.apply(p1, now: wakeAt.addingTimeInterval(240), calendar: cal)
        try check(allowedAgain.suppressed == false && allowedAgain.suggestion != nil, "Unmuted topic allowed again")

        // 7. Accept marks accepted and removes from active list.
        let accepted = try store.accept(allowedAgain.suggestion!.id, now: wakeAt.addingTimeInterval(300))
        try check(accepted.status == .accepted, "Accepted status persisted")

        // 8. Space protocol guidance includes Duo responsive & auto-scaling rules.
        try check(HomeSpaces.protocolGuidance.contains("cantrip.viewport"), "Space guidance documents cantrip.viewport")
        try check(HomeSpaces.protocolGuidance.contains(".duo-split"), "Space guidance documents .duo-split")
    }
}
