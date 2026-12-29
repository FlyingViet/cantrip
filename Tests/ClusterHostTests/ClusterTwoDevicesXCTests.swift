import CantripCluster
import SwiftUI
import XCTest
@testable import Cantrip

/// Tabs that run on another device. A client only ever talks to the coordinator.
@MainActor
final class ClusterTwoDevicesXCTests: TwoDevicesTestCase {
    private func row(_ id: UUID) async throws -> [String: Any]? {
        (try await request("GET", "sessions").json["sessions"] as? [[String: Any]])?.first { $0["id"] as? String == id.uuidString }
    }

    /// Moves as a client does, and returns how long until the tab's row says it is there.
    @discardableResult
    private func move(_ id: UUID, to target: String) async throws -> Double {
        var began = Date()
        var answer = try await request("POST", "sessions/\(id.uuidString)/placement", ["deviceID": target])
        // The tab is back, and its other device still hears that it left.
        while answer.status == 409, answer.json["error"] as? String == "This tab is already moving.", Date().timeIntervalSince(began) < 12 {
            try await Task.sleep(for: .milliseconds(50)) // check:allow-timer: asks again, as a person would
            answer = try await request("POST", "sessions/\(id.uuidString)/placement", ["deviceID": target])
        }
        began = Date()
        XCTAssertEqual(answer.status, 202, "\(answer.json)")
        try await wait("the move to \(target)") {
            let row = try await self.row(id), note = row?["device"] as? [String: Any]
            if note?["state"] as? String == "failed" { XCTFail("move failed: \(note?["message"] ?? "")"); throw TimedOut(what: "move") }
            return note?["state"] == nil && (target == self.me ? row != nil && note == nil : note?["id"] as? String == target)
        }
        return Date().timeIntervalSince(began)
    }

    /// Sends a message and returns every frame a client's stream got until the turn was complete.
    private func turn(_ id: UUID, _ text: String) async throws -> [(name: String, json: [String: Any])] {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port)/api/v1/sessions/\(id.uuidString)/events")!, timeoutInterval: 60)
        r.setValue("Bearer \(device.token)", forHTTPHeaderField: "authorization")
        let (bytes, response) = try await URLSession.shared.bytes(for: r)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TimedOut(what: "the stream: \(response)") }
        let end = Date().addingTimeInterval(20)
        var frames: [(String, [String: Any])] = [], name = "", sent = false
        for try await line in bytes.lines {
            guard Date() < end else { throw TimedOut(what: "the end of the turn") }
            if line.hasPrefix("event: ") { name = String(line.dropFirst(7)) }
            guard line.hasPrefix("data: ") else { continue }
            frames.append((name, (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))) as? [String: Any] ?? [:]))
            if name == "status", !sent { // The first frame: this client is subscribed.
                sent = true
                let answer = try await request("POST", "sessions/\(id.uuidString)/messages", ["text": text, "clientMessageID": UUID().uuidString])
                guard (200..<300).contains(answer.status) else { throw TimedOut(what: "the message: \(answer)") }
            }
            if name == "turnComplete" { break }
        }
        return frames
    }

    /// The same stream without what differs between any two runs: IDs, times, sequence numbers, the
    /// folder's place, and where a burst of text was cut.
    private func normalised(_ frames: [(name: String, json: [String: Any])], folders: [String]) throws -> [String] {
        var names: [String: String] = [:]
        func clean(_ value: Any, _ key: String) -> Any {
            switch value {
            case let d as [String: Any]: return Dictionary(uniqueKeysWithValues: d.map { ($0.key, clean($0.value, $0.key)) })
            case let a as [Any]: return a.map { clean($0, key) }
            case var s as String:
                for f in folders { s = s.replacingOccurrences(of: f, with: "FOLDER") }
                if UUID(uuidString: s) != nil { names[s] = names[s] ?? "ID\(names.count)"; return names[s]! }
                if ISO8601DateFormatter().date(from: s) != nil || key.hasSuffix("At") || key.lowercased().hasSuffix("revision") { return "T" }
                return s
            case is NSNumber where ["seq", "latestSeq", "elapsed", "timestamp"].contains(key) || key.hasSuffix("At") || key.lowercased().contains("ms") || key.lowercased().contains("duration") || key.lowercased().contains("seconds") || key.lowercased().hasSuffix("revision"): return "N"
            default: return value
            }
        }
        var out: [String] = []
        var text = ""
        for (name, json) in frames where name != "sessionsStatus" && name != "homeRevisions" {
            if name == "textDelta" { text += json["delta"] as? String ?? json["text"] as? String ?? ""; continue }
            if !text.isEmpty { out.append("textDelta \(text)"); text = "" }
            let line = "\(name) " + String(decoding: try JSONSerialization.data(withJSONObject: clean(json, ""), options: [.sortedKeys, .withoutEscapingSlashes]), as: UTF8.self)
            if out.last != line { out.append(line) }
        }
        return out
    }

    private func repository(_ name: String) throws -> URL {
        let url = dir.appendingPathComponent("a/projects/\(name)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        try "remember \(name)\n".write(to: url.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        for arguments in [["init", "-q", "-b", "main"], ["add", "."], ["commit", "-qm", "first"]] { _ = try ClusterWorkspace.git(url.path, arguments) }
        return url
    }

    // MARK: Done when

    /// Design section 16, phase 2: a complete turn on a second device, and the client's stream equals a local run's.
    func testATurnOnASecondDeviceStreamsWhatALocalRunStreams() async throws {
        let here = try device.tab(in: try repository("app")), away = try device.tab(in: try repository("app2"))
        try "remember app\n".write(to: dir.appendingPathComponent("a/projects/app2/notes.txt"), atomically: true, encoding: .utf8)
        try await move(away.id, to: other)
        XCTAssertFalse(device.manager.sessions.contains { $0.id == away.id }, "the coordinator no longer runs it")

        let question = "What do the notes say?"
        let local = try await turn(here.id, question), remote = try await turn(away.id, question)
        func asked(_ side: String) -> [[String: Any]] { ScriptedBackend.prompts(dir.appendingPathComponent("\(side)/prompts.jsonl")).filter { $0["user"] as? String == question } }
        let ran = asked("b"), ranHere = asked("a")
        XCTAssertEqual(ran.count, 1, "the turn ran on the second device")
        XCTAssertEqual(ranHere.count, 1, "and only the local one here")
        let folder = try XCTUnwrap(ran.first?["workdir"] as? String)
        XCTAssertTrue(folder.hasPrefix(there.path), folder)
        let (a, b) = (try normalised(local, folders: [here.workdir]), try normalised(remote, folders: [folder]))
        XCTAssertEqual(a, b)
        // Control: the comparison sees one lost frame of any kind.
        for index in remote.indices where ["thinkingSummary", "stepDelta", "textDelta", "turnComplete"].contains(remote[index].name) {
            var damaged = remote
            damaged.remove(at: index)
            XCTAssertNotEqual(a, try normalised(damaged, folders: [folder]), "lost \(remote[index].name)")
        }
        XCTAssertTrue(a.contains { $0.hasPrefix("textDelta ") && $0.contains("remember app") }, "\(a)")
        XCTAssertTrue(a.last?.hasPrefix("turnComplete ") == true)
        XCTAssertGreaterThan(a.count, 5)
        print("TWO-DEVICES turn: \(local.count) local and \(remote.count) remote frames, \(a.count) normalised, equal=\(a == b)")
        if ProcessInfo.processInfo.environment["CANTRIP_TWO_DEVICES_PRINT"] != nil { print(a.joined(separator: "\n")) }
    }

    /// Design section 16, phase 2: an idle tab moves in under 30 seconds and its next turn runs there, both ways.
    func testAnIdleTabMovesBothWaysInUnderThirtySecondsAndRunsItsNextTurn() async throws {
        let folder = try repository("moving")
        let tab = try device.tab(in: folder), id = tab.id
        try tab.updateTab(name: "Moving tab")
        _ = try await turn(id, "First question")
        try "not committed\n".write(to: folder.appendingPathComponent("draft.txt"), atomically: true, encoding: .utf8)
        try "ignored\n".write(to: folder.appendingPathComponent(".env"), atomically: true, encoding: .utf8)
        try await move(id, to: other) // The other device gets its copy of the repository here.
        try await move(id, to: me)

        let out = try await move(id, to: other)
        let there = try await XCTUnwrapAsync(try await self.row(id))
        XCTAssertEqual(there["customTitle"] as? String, "Moving tab")
        let shared = "two-devices-\(id.uuidString)"
        UserDefaults.standard.set(true, forKey: shared)
        defer { UserDefaults.standard.removeObject(forKey: shared) }
        XCTAssertNil(UserDefaults(suiteName: Self.shared!.defaults)?.object(forKey: shared), "control: the two devices share no settings")
        XCTAssertNotNil(UserDefaults(suiteName: Self.shared!.defaults)?.object(forKey: "workdir-\(id.uuidString)"), "the other device keeps its own")
        _ = try await turn(id, "Second question")
        let ran = try XCTUnwrap(ScriptedBackend.prompts(self.there.appendingPathComponent("prompts.jsonl")).last)
        XCTAssertEqual(ran["user"] as? String, "Second question")
        XCTAssertGreaterThan(ran["previousTurns"] as? Int ?? 0, 0, "the other device's backend gets the conversation again")
        XCTAssertTrue((ran["prompt"] as? String)?.contains("This tab moved from") == true)
        let workdir = try XCTUnwrap(ran["workdir"] as? String)
        XCTAssertEqual(try String(contentsOfFile: workdir + "/draft.txt", encoding: .utf8), "not committed\n")
        XCTAssertFalse(FileManager.default.fileExists(atPath: workdir + "/.env"))
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("log.txt"), encoding: .utf8), "done\n", "nothing ran here")

        let back = try await move(id, to: me)
        let again = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        XCTAssertEqual(again.workdir, folder.path)
        XCTAssertEqual(again.messages.filter { $0.role == .user }.map(\.text), ["First question", "Second question"])
        _ = try await turn(id, "Third question")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent("log.txt"), encoding: .utf8), "done\ndone\ndone\n", "work done there came back")
        XCTAssertEqual(try String(contentsOf: folder.appendingPathComponent(".env"), encoding: .utf8), "ignored\n")
        XCTAssertLessThan(out, 30)
        XCTAssertLessThan(back, 30)
        print(String(format: "TWO-DEVICES move: there in %.2f s, back in %.2f s", out, back))
    }

    /// Design section 7.4: a tab that read private data stays, whoever asks, and its bundle is never made.
    func testAPinnedTabRefusesToMoveAndItsExportFailsClosed() async throws {
        let tab = try device.tab(in: try repository("private")), free = try device.tab(in: try repository("free"))
        _ = try await turn(tab.id, "Read my mail"); _ = try await turn(free.id, "Read the notes")
        // What a turn that used Mail saved: the tool call in the tab's saved steps.
        let activity = ToolActivity(id: "tool-9", title: "Search mail", toolName: "mcp__personal__mail_search", state: .succeeded, input: "{}", output: "[]", fileChanges: [], terminalCommand: nil)
        XCTAssertNil(TabPin.scan(tab.id), "control: free before")
        TabPin.note(activity, tab: tab.id)

        let view = try await request("GET", "sessions/\(tab.id.uuidString)/placement").json
        let choice = (view["devices"] as? [[String: Any]])?.first { $0["id"] as? String == other }
        XCTAssertEqual(choice?["eligible"] as? Bool, false)
        XCTAssertTrue((view["reason"] as? String)?.contains("Mail") == true, "\(view)")
        do { try await TabMoves.shared.move(tab.id, to: other); XCTFail("it moved") } catch { XCTAssertEqual((error as? ClusterError)?.code, "pinned", "\(error)") }

        // Straight to the export, past every earlier check.
        let move = UUID().uuidString
        do { _ = try await ClusterRunner.shared.perform("export", ["id": tab.id.uuidString, "move": move]); XCTFail("it was exported") } catch { XCTAssertEqual((error as? ClusterError)?.code, "pinned", "\(error)") }
        XCTAssertThrowsError(try TabBundle.make(TabBundle.Head(tab), device: "desk-a", work: nil, stayed: [])) { XCTAssertEqual(($0 as? ClusterError)?.code, "pinned") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: ClusterRunner.file(move, "tab").path))
        XCTAssertFalse(tab.childMergeHold, "it goes on working here")
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.session(tab.id.uuidString).deviceId }, me)
        XCTAssertTrue(ScriptedBackend.prompts(there.appendingPathComponent("prompts.jsonl")).allSatisfy { $0["user"] as? String != "Read my mail" })
        try await self.move(free.id, to: other) // Control: the same steps move a tab that read nothing private.
        print("TWO-DEVICES pin: refused by placement, move, export and bundle; the free tab moved")
    }

    /// A device running a benchmark takes no tab: refused by the coordinator, and by the device itself.
    func testADeviceRunningABenchmarkTakesNoTab() async throws {
        let tab = try device.tab(in: try repository("bench")), flag = there.appendingPathComponent("benchmark")
        func reason() async throws -> String? {
            ((try await request("GET", "sessions/\(tab.id.uuidString)/placement").json["devices"] as? [[String: Any]])?.first { $0["id"] as? String == other })?["reason"] as? String
        }
        let before = try await reason()
        XCTAssertNil(before, "control: free before")
        // Started a moment ago: the coordinator hasn't heard yet, so the device itself says no.
        try Data().write(to: flag)
        defer { try? FileManager.default.removeItem(at: flag) }
        do { _ = try await ClusterRelay.shared.step(other, "prepare", ["id": tab.id.uuidString], seconds: 20); XCTFail("it took the tab") } catch { XCTAssertEqual((error as? ClusterError)?.code, "benchmark", "\(error)") }
        do { try await TabMoves.shared.move(tab.id, to: other); XCTFail("it moved") } catch { XCTAssertTrue(["benchmark", "not-placeable"].contains((error as? ClusterError)?.code ?? ""), "\(error)") }
        try await wait("the coordinator to hear of it") { ClusterRelay.shared.busy(self.other) != nil }
        let told = try await reason()
        XCTAssertEqual(told, "A benchmark is running on desk-b.")
        do { try await TabMoves.shared.move(tab.id, to: other); XCTFail("it moved") } catch { XCTAssertEqual((error as? ClusterError)?.code, "not-placeable", "\(error)") }
        XCTAssertTrue(device.manager.sessions.contains { $0.id == tab.id })
        XCTAssertFalse(tab.childMergeHold)

        // One that only holds a lease counts too.
        try FileManager.default.removeItem(at: flag)
        try await wait("the end of it") { ClusterRelay.shared.busy(self.other) == nil }
        TabMoves.shared.leases = { [ResourceLease(id: UUID(), resource: "fleet-exclusive:desk-b", ownerLabel: "bench", ownerTabID: nil, ownerGoalID: nil, ownerMilestoneID: nil, ownerPID: nil, acquiredAt: Date(), expiresAt: Date().addingTimeInterval(60), ttlSeconds: 60)] }
        let leased = try await reason()
        XCTAssertEqual(leased, "A benchmark is running on desk-b.")
        TabMoves.shared.leases = { [] }
        try await move(tab.id, to: other) // Control: it takes the tab once nothing runs.
        print("TWO-DEVICES benchmark: refused by process, by the device and by lease; taken afterwards")
    }

    /// A move that fails half-way leaves the tab working where it was.
    func testAFailedMoveLeavesTheTabWhereItWas() async throws {
        let folder = try repository("failing"), tab = try device.tab(in: folder)
        try ("token = \"" + "ghp_" + String(repeating: "aB3dE5", count: 6) + "\"\n").write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        do { try await TabMoves.shared.move(tab.id, to: other); XCTFail("it moved") } catch { XCTAssertEqual((error as? ClusterError)?.code, "secret", "\(error)") }
        XCTAssertFalse(tab.childMergeHold)
        try "fine again\n".write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        _ = try await turn(tab.id, "Still here")
        XCTAssertEqual(ScriptedBackend.prompts(dir.appendingPathComponent("a/prompts.jsonl")).last?["user"] as? String, "Still here")
    }

    private func lose(_ step: String?) throws {
        let file = there.appendingPathComponent("lose")
        if let step { try step.write(to: file, atomically: true, encoding: .utf8) } else if FileManager.default.fileExists(atPath: file.path) { try FileManager.default.removeItem(at: file) }
    }

    private func onlyThere(_ id: UUID, _ text: String) async throws {
        try await wait("its row") { try await self.row(id)?["device"] != nil && ClusterRunner.shared.state.left[id.uuidString] != nil }
        XCTAssertFalse(device.manager.sessions.contains { $0.id == id })
        try await wait("it to open there") {
            let status = try await self.request("GET", "sessions/\(id.uuidString)").status
            XCTAssertTrue([200, 503].contains(status), "a tab that is still opening is never \"not found\": \(status)")
            return status == 200
        }
        _ = try await turn(id, text)
        XCTAssertEqual(ScriptedBackend.prompts(there.appendingPathComponent("prompts.jsonl")).filter { $0["user"] as? String == text }.count, 1)
        XCTAssertTrue(ScriptedBackend.prompts(dir.appendingPathComponent("a/prompts.jsonl")).allSatisfy { $0["user"] as? String != text })
    }

    /// The hand-over happened and the answer didn't come: the tab runs on exactly one device, the new one.
    func testALostAnswerLeavesTheTabOnExactlyOneDevice() async throws {
        TabMoves.shared.activateSeconds = 1
        TabMoves.shared.settleSeconds = 0.3
        defer { (TabMoves.shared.activateSeconds, TabMoves.shared.settleSeconds) = (300, 60); try? lose(nil) }
        let answered = try device.tab(in: try repository("lost-answer"))
        try lose("activate!")
        try await TabMoves.shared.move(answered.id, to: other)
        try lose(nil)
        try await onlyThere(answered.id, "After a lost answer")

        let unheard = try device.tab(in: try repository("lost-step"))
        try lose("activate")
        try await TabMoves.shared.move(unheard.id, to: other)
        XCTAssertFalse(device.manager.sessions.contains { $0.id == unheard.id })
        try lose(nil) // The device reports the tab it still holds ready, and is told to open it.
        try await onlyThere(unheard.id, "After a lost step")

        // Home again, and the other device never hears that it left: it is told when it next reports.
        try lose("retire")
        Task { try? await TabMoves.shared.move(answered.id, to: me) }
        try await wait("it to be back") { self.device.manager.sessions.contains { $0.id == answered.id } }
        _ = try await turn(answered.id, "Back home")
        XCTAssertEqual(ScriptedBackend.prompts(dir.appendingPathComponent("a/prompts.jsonl")).last?["user"] as? String, "Back home")

        // It returns while its old copy is still open there: what runs is the tab as it is now.
        try await wait("the way there") {
            do { try await TabMoves.shared.move(answered.id, to: self.other); return true } catch let e as ClusterError where e.code == "moving" { return false }
        }
        try lose(nil)
        try await onlyThere(answered.id, "There again")
        let last = try XCTUnwrap(ScriptedBackend.prompts(there.appendingPathComponent("prompts.jsonl")).last)
        XCTAssertEqual(last["previousTurns"] as? Int, 2, "both earlier turns, one of them made at home")
    }

    /// A move that can't start says so at once. Accepted and then failed, the tab would show a failed move for minutes.
    func testAMoveThatCannotStartYetIsRefusedAndNeverShownAsFailed() async throws {
        let tab = try device.tab(in: try repository("settling")), id = tab.id
        func failed() async throws -> Bool { (try await self.row(id)?["device"] as? [String: Any])?["state"] as? String == "failed" }
        TabMoves.shared.settleSeconds = 2
        defer { TabMoves.shared.settleSeconds = 60; try? lose(nil) }
        // The other device reports a copy it should have let go, and is slow to hear so.
        try lose("retire")
        ClusterRelay.shared.onReport?(other, [id.uuidString: 0], [:])
        try await Task.sleep(for: .milliseconds(100)) // check:allow-timer: the report is handled in its own main-thread turn
        let early = try await request("POST", "sessions/\(id.uuidString)/placement", ["deviceID": other])
        XCTAssertEqual(early.status, 409, "\(early.json)")
        XCTAssertEqual(early.json["error"] as? String, "This tab is already moving.")
        let shown = try await failed()
        XCTAssertFalse(shown)
        try lose(nil)
        try await move(id, to: other) // Control: the same request is taken once that is over.

        // Asked twice in one turn: the second is refused, and the first goes on.
        try await wait("the way back") {
            do { try TabMoves.shared.start(id, to: self.me); return true } catch let e as ClusterError where e.code == "moving" { return false }
        }
        XCTAssertThrowsError(try TabMoves.shared.start(id, to: me)) { XCTAssertEqual(($0 as? ClusterError)?.code, "moving") }
        try await wait("it to be back") {
            let bad = try await failed()
            XCTAssertFalse(bad, "a second request must not mark the first one failed")
            if bad { throw TimedOut(what: "the first move") }
            return self.device.manager.sessions.contains { $0.id == id }
        }
    }

    private func change(_ id: UUID, _ what: [String: Any]) async throws {
        let file = there.appendingPathComponent("change")
        try JSONSerialization.data(withJSONObject: what.merging(["id": id.uuidString]) { $1 }).write(to: file, options: .atomic)
        try await wait("the change there") { !FileManager.default.fileExists(atPath: file.path) }
    }

    /// A tab that comes from a member can't loosen this device's rules, start work here, or open another project.
    func testATabFromAMemberBringsNoNewRightsHome() async throws {
        let folder = try repository("rights"), tab = try device.tab(in: folder), id = tab.id
        var metadata = tab.tabMetadata
        (metadata.sandboxMode, metadata.postTurnGateEnabled) = (.workspaceWrite, false)
        tab.tabMetadata = metadata; metadata.save(id: id)
        try await move(id, to: other)
        try await change(id, ["settings": ["sandboxMode": "off", "postTurnGateEnabled": true, "customTitle": "Renamed there"], "queue": "Run this at home"])
        try id.uuidString.write(to: there.appendingPathComponent("late"), atomically: true, encoding: .utf8)
        try await move(id, to: me)
        let back = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        XCTAssertEqual(back.tabMetadata.sandboxMode, .workspaceWrite)
        XCTAssertEqual(back.tabMetadata.postTurnGateEnabled, false)
        XCTAssertEqual(back.tabMetadata.customTitle, "Renamed there", "control: what grants nothing travels")
        XCTAssertEqual(back.queued.map(\.text), ["Run this at home"])
        XCTAssertTrue(back.queuePaused, "its queue waits for the user")
        try await Task.sleep(for: .milliseconds(600)) // check:allow-timer: gives a message that must not run the time to
        XCTAssertFalse(FileManager.default.fileExists(atPath: there.appendingPathComponent("late").path), "control: the member did send one")
        XCTAssertTrue(ScriptedBackend.prompts(dir.appendingPathComponent("a/prompts.jsonl")).allSatisfy { !["Run this at home", "Sent by the member"].contains($0["user"] as? String) })

        let secret = try repository("not-for-members"), wanders = try device.tab(in: try repository("wanders"))
        try await move(wanders.id, to: other)
        try await change(wanders.id, ["workdir": secret.path])
        do { try await TabMoves.shared.move(wanders.id, to: me); XCTFail("it opened another project") } catch { XCTAssertEqual((error as? ClusterError)?.code, "other-project", "\(error)") }
        XCTAssertFalse(device.manager.sessions.contains { $0.id == wanders.id })
    }

    private func post(_ id: UUID, _ text: String) async throws {
        let answer = try await request("POST", "sessions/\(id.uuidString)/messages", ["text": text, "clientMessageID": UUID().uuidString])
        XCTAssertTrue((200..<300).contains(answer.status), "\(answer)")
    }

    private func sent(_ side: String, _ id: String) -> [[String: Any]] {
        ScriptedBackend.prompts(dir.appendingPathComponent("\(side)/prompts.jsonl")).filter { "\($0["prompt"] ?? "")\($0["user"] ?? "")".contains(id) }
    }

    /// Design section 16, phase 2: a working tab moves at its next step and finishes the task there, each step done once; then the same way home.
    func testAWorkingTabMovesAtItsNextStepAndFinishesThere() async throws {
        let name = "steps-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        func steps(_ folder: String) -> [String] { ((try? String(contentsOfFile: folder + "/steps.txt", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        let all = (1...6).map { "step \($0)" }
        Self.shared!.limit(4, on: "a")
        try await post(id, "Do the six steps for \(name)")
        try await wait("its first step") { steps(folder.path).count >= 1 }
        XCTAssertTrue(tab.isStreaming, "control: it is in the middle of a turn")
        let seconds = try await move(id, to: other)
        Self.shared!.limit(nil, on: "a")
        let here = steps(folder.path)
        XCTAssertLessThan(here.count, 6, "it stopped at a step, not at the end")
        try await wait("the run to go on there") { !self.sent("b", name).isEmpty }
        let ran = try XCTUnwrap(sent("b", name).first), workdir = try XCTUnwrap(ran["workdir"] as? String), prompt = ran["prompt"] as? String ?? ""
        XCTAssertTrue(prompt.contains("\(here.count) steps are done") && prompt.contains("Do the six steps") && prompt.contains("Its folder is \(workdir) here"), prompt)
        XCTAssertFalse(prompt.contains("interrupted mid-run"), prompt)
        try await wait("the end of the task") { steps(workdir) == all }
        try await wait("the turn's end") { try await self.row(id)?["isStreaming"] as? Bool == false }
        XCTAssertEqual(steps(folder.path), here, "nothing more ran here")
        XCTAssertEqual(sent("a", name).count, 1)
        XCTAssertEqual(sent("b", name).count, 1)

        // What the steps did outside their device is written down once each, under the device that did it.
        let record = { ClusterHost.shared.withKernel { $0.intents(id.uuidString) } ?? [] }
        try await wait("the last step's result") { record().filter { $0.state == "done" }.count == 6 }
        XCTAssertEqual(record().map(\.key), (1...6).map { OutsideActions.key(id, ScriptedBackend.command($0)) })
        XCTAssertEqual(record().map(\.deviceId), Array(repeating: me, count: here.count) + Array(repeating: other, count: 6 - here.count))
        XCTAssertEqual(Set(record().map(\.kind)), ["github"])

        // Asked for from a client while it runs there: the main device knows the request, so it goes on by itself at home.
        let again = "again-\(name)"
        try FileManager.default.removeItem(atPath: workdir + "/steps.txt")
        Self.shared!.limit(4)
        try await post(id, "Do the six steps, \(again)")
        try await wait("its first step there") { steps(workdir).count >= 1 }
        try await move(id, to: me)
        try await wait("the end of the task at home") { steps(folder.path) == all }
        XCTAssertEqual(sent("b", again).count, 1); XCTAssertEqual(sent("a", again).count, 1)
        print(String(format: "TWO-DEVICES working tab: moved in %.2f s after step \(here.count), six steps once each, and home again", seconds))
    }

    private func lines(_ folder: String, _ file: String = "steps.txt") -> [String] { ((try? String(contentsOfFile: folder + "/\(file)", encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
    private func ship(_ id: UUID) -> TabShips.Ship? { TabShips.load(id, host: .shared) }
    private func hostedThere(_ id: UUID) -> Bool {
        let file = there.appendingPathComponent("cantrip-xctest-home-b/Library/Application Support/Cantrip/cluster/sessions.json")
        return (try? PrivateFile.read(ClusterRunner.Saved.self, from: file))?.hosted[id.uuidString] != nil
    }
    /// A turn is running there and waits after `limit` of its six steps to be interrupted. Returns its folder there.
    private func working(_ id: UUID, _ name: String, _ text: String, copies: Double, limit: Int = 4) async throws -> String {
        Self.shared!.limit(limit)
        try await move(id, to: other)
        try await change(id, ["copies": copies])
        try await post(id, text)
        try await wait("the turn there") { !self.sent("b", name).isEmpty }
        return try XCTUnwrap(sent("b", name).first?["workdir"] as? String)
    }

    /// Design section 16, phase 2, item 4: the device dies in the middle of a turn. The task goes on here from its
    /// last copy within the grace period and a minute; the old device, started again, is refused and keeps its work apart.
    func testAKilledDevicesTaskGoesOnHereAndTheOldDeviceIsRefused() async throws {
        (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (2, 1)
        defer { (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (180, 60) }
        let name = "killed-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        let epoch = ClusterHost.shared.withKernel { $0.session(id.uuidString).epoch } ?? 0
        let workdir = try await working(id, name, "Do the six steps inside for \(name)", copies: 0.2)
        try await wait("a copy with a step in it") { self.lines(workdir).count >= 3 && self.ship(id)?.running == true }
        let before = try await XCTUnwrapAsync(try await self.row(id)), cursor = (before["latestSeq"] as? NSNumber)?.uint64Value ?? 0
        await AgentMemory.sample()
        XCTAssertTrue(AgentMemory.isMeasuring, "a device that shares its tabs measures what they take here")
        XCTAssertEqual(AgentMemory.samples().last.map { [$0.here, $0.away] }, [0, 1], "one tab works, on the other device")
        Self.shared!.kill()
        let died = Date(), there = lines(workdir)
        XCTAssertLessThan(there.count, 6, "control: it died in the middle")
        try await wait("the task to go on here", seconds: 62) { !self.sent("a", name).isEmpty }
        let took = Date().timeIntervalSince(died)
        XCTAssertLessThan(took, TabMoves.shared.graceSeconds + 60)
        let ran = try XCTUnwrap(sent("a", name).first), prompt = ran["prompt"] as? String ?? ""
        XCTAssertEqual(ran["workdir"] as? String, folder.path)
        XCTAssertTrue(prompt.contains("interrupted mid-run") && prompt.contains("desk-b went offline"), prompt)
        try await wait("the end of the task") { self.lines(folder.path) == (1...6).map { "step \($0)" } }
        let back = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        try await wait("the turn's end") { !back.isStreaming }
        XCTAssertTrue(back.messages.contains { $0.role == .error && $0.text.hasPrefix(RunJournal.lostReason) }, "the user is told")
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.session(id.uuidString).epoch }, epoch + 2)
        XCTAssertGreaterThan(StateStore.shared.latestSeq(for: id), cursor + 1_000, "no client's cursor is ahead of the tab")
        XCTAssertNil(ship(id), "its copy is gone once it is home")

        XCTAssertTrue(hostedThere(id), "control: the old device thinks it has the tab")
        let asked = sent("b", name).count
        try lose("retire") // It isn't told that the tab left, only that the tab isn't its own: it must wait by itself.
        defer { try? lose(nil) }
        try Self.shared!.start()
        try await wait("the old device") { ClusterRelay.shared.isOnline(self.other) }
        try await change(id, ["continue": true]) // Not even Continue starts it.
        try await Task.sleep(for: .seconds(2)) // check:allow-timer: gives a run that must not start the time to
        XCTAssertTrue(hostedThere(id), "control: it still thinks the tab is there")
        XCTAssertEqual(sent("b", name).count, asked, "nothing went on there")
        try lose(nil)
        try await wait("the old device to let go") { !self.hostedThere(id) }
        try await wait("its work kept apart") { (try? ClusterWorkspace.git(workdir, ["for-each-ref", "refs/cantrip/orphan"]).text.contains(id.uuidString.lowercased())) == true }
        let kept = try ClusterWorkspace.git(workdir, ["show", "refs/cantrip/orphan/\(id.uuidString.lowercased())-\(epoch + 1):steps.txt"]).text
        XCTAssertEqual(kept.split(separator: "\n").map(String.init), there)
        try await Task.sleep(for: .milliseconds(800)) // check:allow-timer: gives a run that must not start the time to
        XCTAssertEqual(sent("b", name).count, asked, "nothing went on there")
        XCTAssertEqual(lines(workdir), there)
        XCTAssertTrue(device.manager.sessions.contains { $0.id == id })
        print(String(format: "TWO-DEVICES killed: went on here %.1f s after the kill (grace %.0f s) from %d of %d steps; the old device was refused and kept its tree", took, TabMoves.shared.graceSeconds, (prompt.contains("step") ? 1 : 0), there.count))
    }

    /// The device is lost right after it took a message, before a row or a copy said so. The tab comes home and the user is told.
    func testATurnNobodyHeardOfYetIsntForgotten() async throws {
        (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (1, 1)
        defer { (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (180, 60) }
        let name = "early-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        try await move(id, to: other)
        try await wait("the copy from its arrival") { self.ship(id)?.running == false }
        try lose("rows ship")
        try await post(id, "Do the six steps inside for \(name)")
        try await wait("the turn there") { !self.sent("b", name).isEmpty }
        XCTAssertEqual(ship(id)?.running, false, "control: no copy knows of the turn")
        Self.shared!.kill()
        try await wait("the tab here", seconds: 40) { self.device.manager.sessions.contains { $0.id == id } }
        let back = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        XCTAssertTrue(back.messages.contains { $0.role == .error && $0.text.hasPrefix(RunJournal.lostReason) && $0.text.contains("send that again") }, "\(back.messages.map(\.text))")
        XCTAssertTrue(sent("a", name).isEmpty, "a message that isn't in the copy can't start by itself")
        try lose(nil)
        try Self.shared!.start()
        try await wait("the old device to let go") { ClusterRelay.shared.isOnline(self.other) && !self.hostedThere(id) }
        print("TWO-DEVICES early loss: the tab came home and says to send the message again")
    }

    private struct Frame: @unchecked Sendable { var id: UInt64?; var name: String; var json: [String: Any] }
    /// A client's stream from `after` (its Last-Event-ID) until `done`, which gets every frame so far.
    private func stream(_ id: UUID, after: UInt64? = nil, seconds: Double = 40, until done: @escaping @Sendable ([Frame]) -> Bool) async throws -> [Frame] {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port)/api/v1/sessions/\(id.uuidString)/events")!, timeoutInterval: 60)
        r.setValue("Bearer \(device.token)", forHTTPHeaderField: "authorization")
        if let after { r.setValue("\(after)", forHTTPHeaderField: "last-event-id") }
        let (bytes, response) = try await URLSession.shared.bytes(for: r), end = Date().addingTimeInterval(seconds)
        defer { bytes.task.cancel() }
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { throw TimedOut(what: "the stream: \(response)") }
        var frames: [Frame] = [], name = "", number: UInt64?
        for try await line in bytes.lines {
            guard Date() < end else { throw TimedOut(what: "the stream, after \(frames.map(\.name))") }
            if line.hasPrefix("id: ") { number = UInt64(line.dropFirst(4)) }
            if line.hasPrefix("event: ") { name = String(line.dropFirst(7)) }
            guard line.hasPrefix("data: ") else { continue }
            frames.append(Frame(id: number, name: name, json: (try? JSONSerialization.jsonObject(with: Data(line.dropFirst(6).utf8))) as? [String: Any] ?? [:]))
            number = nil
            if done(frames) { break }
        }
        return frames
    }
    /// The tab's own events: what a client counts by.
    nonisolated private func events(_ frames: [Frame]) -> [Frame] { frames.filter { $0.id != nil && $0.name != "status" } }

    // MARK: What the clients' own suites replay

    /// Writes what a client got to `Tests/Fixtures/cluster/<name>.json` (`CANTRIP_WRITE_CLUSTER_FIXTURES=1`), without IDs, places
    /// and names from this Mac, and returns what is recorded there. The iPhone, Home window and Windows clients replay it.
    private func recording(_ name: String, _ live: [String: Any], folders: [String]) throws -> [String: Any] {
        let file = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/cluster/\(name).json")
        if ProcessInfo.processInfo.environment["CANTRIP_WRITE_CLUSTER_FIXTURES"] != nil {
            var text = String(decoding: try JSONSerialization.data(withJSONObject: live, options: [.sortedKeys, .withoutEscapingSlashes, .prettyPrinted]), as: UTF8.self)
            for f in folders { text = text.replacingOccurrences(of: f, with: "/work/app") }
            let me = me, mine: String = (ClusterHost.shared.withKernel { k -> String in k.device(me)?.name ?? "" }) ?? ""
            for name in [me, mine] where !name.isEmpty { text = text.replacingOccurrences(of: name, with: "desk-a") }
            var seen: [String: String] = [:]
            let uuid = try NSRegularExpression(pattern: "[0-9A-Fa-f]{8}(-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}")
            for match in uuid.matches(in: text, range: NSRange(text.startIndex..., in: text)).reversed() {
                let range = Range(match.range, in: text)!, id = String(text[range]).uppercased()
                seen[id] = seen[id] ?? String(format: "00000000-0000-4000-8000-%012d", seen.count + 1)
                text.replaceSubrange(range, with: seen[id]!)
            }
            for word in [NSUserName(), NSHomeDirectory(), dir.path, there.path, "/Users/", "/var/folders", device.token] + [Host.current().localizedName].compactMap({ $0 }) {
                guard !text.contains(word) else { throw TimedOut(what: "a recording without \(word.prefix(3))…") }
            }
            try Data((text + "\n").utf8).write(to: file, options: .atomic)
        }
        return try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: file)) as? [String: Any])
    }
    /// A tab as the clients read it, with the parts they show it by.
    private func snapshot(_ id: UUID, _ query: String = "") async throws -> [String: Any] {
        let answer = try await request("GET", "sessions/\(id.uuidString)\(query)").json, session = try XCTUnwrap(answer["session"] as? [String: Any], "\(answer)")
        let shown = ["id", "title", "workdir", "isStreaming", "canResume", "councilMode", "queuedCount", "status", "messages", "device", "deletedMessageIDs", "supportsPagedHistory", "supportsSSE",
                     "supportsSeqSync", "latestSeq", "historyRevision", "historyStartID", "hasOlderMessages", "previousMessageID", "isDelta", "deltaAnchorID", "afterSeq", "backgroundTaskIDs"]
        return session.filter { shown.contains($0.key) }
    }
    private func recorded(_ frames: [Frame]) -> [[String: Any]] {
        frames.filter { !["sessionsStatus", "homeRevisions"].contains($0.name) }.map { f in
            var out: [String: Any] = ["event": f.name, "data": f.json]
            out["id"] = f.id.map(String.init)
            return out
        }
    }
    private func frames(_ recorded: Any?) -> [(name: String, json: [String: Any])] {
        (recorded as? [[String: Any]] ?? []).map { ($0["event"] as? String ?? "", $0["data"] as? [String: Any] ?? [:]) }
    }

    /// Design section 16, phase 2, item 1, on every client: they replay this recording of the same turn here and there.
    func testTheTurnTheClientsReplayIsWhatTheHostSends() async throws {
        let question = "What do the notes say?"
        var live: [String: Any] = [:], folders: [String] = []
        for side in ["local", "remote"] {
            let name = "replay-\(side)-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
            try "remember app\n".write(to: dir.appendingPathComponent("a/projects/\(name)/notes.txt"), atomically: true, encoding: .utf8)
            folders.append(tab.workdir)
            if side == "remote" { try await move(id, to: other) }
            let before = try await snapshot(id)
            async let watched = stream(id) { $0.last?.name == "turnComplete" }
            try await Task.sleep(for: .milliseconds(400)) // check:allow-timer: the client connects first
            try await post(id, question)
            let got = try await watched
            if side == "remote" { folders.append(try XCTUnwrap(sent("b", question).last?["workdir"] as? String)) }
            let after = try await snapshot(id)
            live[side] = ["before": before, "frames": recorded(got), "after": after]
        }
        let noted = ["local", "remote"].map { ((live[$0] as? [String: Any])?["after"] as? [String: Any])?["device"] as? [String: Any] }
        XCTAssertNil(noted[0])
        XCTAssertEqual(noted[1]?["id"] as? String, other, "an open tab says where it runs, as its row does")
        let kept = try recording("client-turn", live, folders: folders)
        for side in ["local", "remote"] {
            let now = frames((live[side] as? [String: Any])?["frames"]), then = frames((kept[side] as? [String: Any])?["frames"])
            XCTAssertEqual(try normalised(now, folders: folders), try normalised(then, folders: ["/work/app"]), "\(side): record it again")
        }
    }

    /// Design section 16, phase 2, item 7: a client that reconnects in the middle of a turn to a tab another device runs
    /// gets every event once, or one resync; also when that device was lost meanwhile and the tab went on here.
    func testAClientThatReconnectsMissesNothingWhicheverDeviceRunsTheTab() async throws {
        (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (2, 1)
        defer { (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (180, 60) }
        let name = "stream-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        try await move(id, to: other)
        // One client stays connected, the other drops off in the middle and comes back.
        async let whole = stream(id) { $0.last?.name == "turnComplete" }
        async let start = stream(id) { self.events($0).count >= 5 }
        try await Task.sleep(for: .milliseconds(400)) // check:allow-timer: both clients connect first
        try await post(id, "Do the six steps inside for \(name)")
        let first = events(try await start), cursor = try XCTUnwrap(first.last?.id)
        try await Task.sleep(for: .milliseconds(1_200)) // check:allow-timer: it misses a step or two
        let rest = try await stream(id, after: cursor) { $0.last?.name == "turnComplete" }, all = events(try await whole)
        XCTAssertTrue(sent("a", name).isEmpty, "control: the turn ran on the other device")
        XCTAssertGreaterThan(all.count, first.count + 5)
        XCTAssertLessThanOrEqual(rest.filter { $0.name == "resync" }.count, 1)
        if !rest.contains(where: { $0.name == "resync" }) {
            XCTAssertEqual((first + events(rest)).map { "\($0.id!) \($0.name)" }, all.map { "\($0.id!) \($0.name)" })
        }
        // Caught up: nothing twice.
        let last = try XCTUnwrap(all.last?.id)
        let quiet = try await stream(id, after: last) { $0.contains { $0.name == "sessionsStatus" } }
        XCTAssertTrue(events(quiet).isEmpty && !quiet.contains { $0.name == "resync" }, "\(quiet.map(\.name))")

        // The next turn's device is lost while the client watches. What it saw last isn't in the copy.
        try FileManager.default.removeItem(atPath: try XCTUnwrap(sent("b", name).first?["workdir"] as? String) + "/steps.txt")
        try await change(id, ["copies": 60.0])
        let shown = try await snapshot(id)
        async let watched = stream(id, after: last) { self.events($0).filter { $0.name == "stepDelta" }.count >= 4 }
        try await Task.sleep(for: .milliseconds(300)) // check:allow-timer: the client connects first
        try await post(id, "Do the six steps inside again for \(name)")
        let watching = try await watched, before = events(watching), seen = try XCTUnwrap(before.last?.id), during = try await snapshot(id)
        try await wait("the copy from the start of the turn") { self.ship(id)?.running == true } // Without it there is nothing to go on from.
        Self.shared!.kill()
        try await wait("the task to go on here", seconds: 62) { !self.sent("a", name).isEmpty }
        let after = try await stream(id, after: seen) { $0.last?.name == "turnComplete" }
        XCTAssertEqual(after.filter { $0.name == "resync" }.count, 1, "\(after.map(\.name))")
        let resync = try XCTUnwrap((after.first { $0.name == "resync" }?.json["latestSeq"] as? NSNumber)?.uint64Value)
        XCTAssertGreaterThan(resync, seen)
        // For the clients' suites: what they had, saw and are told, and the answer when they ask from what they saw last.
        let final = try await snapshot(id), tail = (during["messages"] as? [[String: Any]])?.last?["id"] as? String ?? ""
        let answer = try await snapshot(id, "?afterMessageID=\(tail)&afterSeq=\((during["latestSeq"] as? NSNumber)?.intValue ?? 0)")
        let kept = try recording("client-lost", ["before": shown, "frames": recorded(watching), "during": during, "afterLoss": recorded(after), "answer": answer, "after": final],
                                 folders: [folder.path, try XCTUnwrap(sent("b", name).first?["workdir"] as? String)])
        XCTAssertEqual(frames(kept["afterLoss"]).first { $0.name == "resync" }?.json["reason"] as? String, after.first { $0.name == "resync" }?.json["reason"] as? String, "record it again")
        let live = events(after).compactMap(\.id)
        XCTAssertFalse(live.isEmpty)
        XCTAssertEqual(live, Array(Set(live)).sorted(), "each once, in order")
        XCTAssertGreaterThan(try XCTUnwrap(live.first), resync, "nothing the client would take for one it has")
        print("TWO-DEVICES stream: \(all.count) events, \(first.count) before the drop, \(events(rest).count) after it, \(rest.filter { $0.name == "resync" }.count) resync; after the loss 1 resync from \(seen) to \(resync), then \(live.count) events")
        try Self.shared!.start()
        try await wait("the old device") { ClusterRelay.shared.isOnline(self.other) && !self.hostedThere(id) }
    }

    /// Automatic placement: a new tab's first message runs on the best eligible device; off, or for a tab that has to stay, here.
    func testANewTabStartsOnTheBestDeviceAndAPrivateOneStays() async throws {
        let host = ClusterHost.shared, benchmark = there.appendingPathComponent("benchmark")
        func room(_ gb: Double) async { device.freeRamGB = gb; await ClusterSettings.probeSelf() }
        /// Where a new tab's first message ran.
        func first(_ what: String, _ prepare: (ChatSession) -> Void = { _ in }) async throws -> String {
            let name = "new-\(what)-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
            prepare(tab)
            if ["private", "pinned"].contains(what) { XCTAssertFalse(AutoPlacement.takes(tab, "Read \(name)", nil), "\(what): not even considered") }
            if ["best", "benchmark", "cordoned", "again"].contains(what) {
                let chosen = await TabMoves.shared.bestDevice(workdir: tab.workdir, backend: "claude")
                XCTAssertEqual(chosen, what == "best" ? other : nil, "\(what): chosen, before any move is tried")
            }
            if tab.isPrivate { tab.submitRemote("Read \(name)", fromUser: true) } else { try await post(id, "Read \(name)") }
            try await wait("the first message of \(name)") { self.sent("a", name).count + self.sent("b", name).count > 0 }
            let side = sent("b", name).isEmpty ? "here" : "there"
            try await wait("the end of the turn") { side == "here" ? !tab.isStreaming : TabPlacements.away(id)?.row["isStreaming"] as? Bool == false }
            XCTAssertEqual(sent("a", name).count + sent("b", name).count, 1, "\(what): once")
            XCTAssertEqual(TabPlacements.away(id) == nil, side == "here", what)
            if side == "here" { XCTAssertFalse(tab.childMergeHold); XCTAssertTrue(tab.queued.isEmpty) }
            let note = try await row(id)?["device"] as? [String: Any]
            XCTAssertNotEqual(note?["state"] as? String, "failed", what)
            if what == "again" { // Only the first message chooses.
                await room(3)
                try await post(id, "Read it again, \(name)")
                try await wait("the second message") { self.sent("a", name).count == 2 }
                XCTAssertNil(TabPlacements.away(id))
            }
            return side
        }
        await room(3)
        defer { _ = host.withKernel { try? $0.setAutoPlace(false) } }
        XCTAssertEqual(host.withKernel { $0.autoPlace }, false, "it ships off")
        let off = try await first("off")
        _ = try await SettingsManifest.handle(["action": "cluster.autoPlace.on"], local: true)
        XCTAssertEqual(host.withKernel { $0.autoPlace }, true)
        let best = try await first("best")
        let isPrivate = try await first("private") { $0.isPrivate = true }
        let pinned = try await first("pinned") { TabPin.pin($0.id, "It used Mail, which stays on this device.") }
        try Data().write(to: benchmark)
        try await wait("the benchmark") { ClusterRelay.shared.busy(self.other) != nil }
        let measured = try await first("benchmark")
        try FileManager.default.removeItem(at: benchmark)
        try await wait("its end") { ClusterRelay.shared.busy(self.other) == nil }
        _ = host.withKernel { try? $0.cordon(self.other) }
        let cordoned = try await first("cordoned")
        _ = host.withKernel { try? $0.uncordon(self.other) }
        await room(8)
        ClusterSettings.recordOwnSignins() // As a second after any turn ended: the sign-ins are still this device's own.
        let equal = try await first("again")
        XCTAssertEqual([off, best, isPrivate, pinned, measured, cordoned, equal], ["here", "there", "here", "here", "here", "here", "here"])
        print("TWO-DEVICES placement: off \(off), 3 against 8 GB free \(best), private \(isPrivate), pinned \(pinned), benchmark \(measured), cordoned \(cordoned), equal room \(equal)")
        // The chosen device doesn't answer: the message doesn't wait for it long, and runs here.
        await room(3)
        AutoPlacement.patienceSeconds = 3
        defer { AutoPlacement.patienceSeconds = 60 }
        try lose("prepare")
        defer { try? lose(nil) }
        let failed = try await first("failed")
        XCTAssertEqual(failed, "here")
        await room(8)
    }

    /// What the lost device did outside after its last copy isn't done twice: the same action asks first.
    func testWhatALostDeviceDidOutsideAsksBeforeItHappensAgain() async throws {
        TabMoves.shared.graceSeconds = 1
        defer { TabMoves.shared.graceSeconds = 180 }
        let name = "outside-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        let workdir = try await working(id, name, "Do the six steps for \(name)", copies: 60, limit: 1)
        let record = { ClusterHost.shared.withKernel { $0.intents(id.uuidString) } ?? [] }
        try await wait("the turn's copy") { self.ship(id)?.running == true }
        Self.shared!.limit(4) // The copy holds the first step at most, so what comes now is lost with the device.
        try await wait("two actions") { record().filter { $0.state == "done" }.count >= 2 }
        Self.shared!.kill()
        let there = lines(workdir)
        XCTAssertLessThan(there.count, 6)
        try await wait("the task to go on here", seconds: 62) { !self.sent("a", name).isEmpty }
        try await wait("its first step to be asked about") { !self.lines(folder.path, "refused.txt").isEmpty }
        let here = lines(folder.path)
        XCTAssertLessThan(here.count, there.count, "the step that already happened wasn't done again")
        XCTAssertEqual(here, Array(there.prefix(here.count)))
        XCTAssertFalse(record().contains { $0.deviceId == me && $0.state == "done" }, "nothing was done here: \(record().map { "\($0.deviceId) \($0.state)" })")
        XCTAssertTrue(lines(folder.path, "refused.txt").joined().contains("again"), "\(lines(folder.path, "refused.txt"))")
        XCTAssertTrue(record().contains { $0.state == "known" }, "\(record().map(\.state))")
        XCTAssertTrue((sent("a", name).first?["prompt"] as? String)?.contains("changed something on GitHub") == true)
        XCTAssertEqual(Set(record().filter { ["known", "unknown"].contains($0.state) }.map(\.deviceId)), [other])
        try Self.shared!.start()
        try await wait("the old device to let go") { !self.hostedThere(id) }
        print("TWO-DEVICES lost action: \(record().map(\.state)); asked before it ran again")
    }

    /// The device acts on something private in the moment the main device takes its tab over: the old copy doesn't go on here.
    func testATakeOverStopsWhenTheTabJustActedOnSomethingPrivate() async throws {
        let name = "moment-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        try await move(id, to: other)
        try await wait("its copy") { self.ship(id) != nil }
        Self.shared!.kill()
        try await wait("the device to be missed") { !ClusterRelay.shared.isOnline(self.other) }
        defer { TabShips.at = nil }
        TabShips.at = { moment, tab in if moment == .takingOver { TabShips.remove(tab, host: .shared) } }
        do { try await TabMoves.shared.move(id, to: me); XCTFail("it went on from the old copy") } catch { XCTAssertEqual((error as? ClusterError)?.code, "changed", "\(error)") }
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.session(id.uuidString).deviceId }, other)
        XCTAssertFalse(device.manager.sessions.contains { $0.id == id })
        XCTAssertNil(ClusterRunner.shared.state.staged[id.uuidString], "nothing is left half done")
        TabShips.at = nil
        try Self.shared!.start()
        try await wait("the device") { ClusterRelay.shared.isOnline(self.other) }
        XCTAssertTrue(hostedThere(id))
    }

    /// A device says a number for its tab's last event that no tab has, and is lost: the tab still comes home and goes on.
    func testARowWithAnImpossibleNumberDoesntStopATakeOver() async throws {
        let name = "number-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        try await move(id, to: other)
        try await wait("its copy") { self.ship(id) != nil }
        Self.shared!.kill()
        try await wait("the device to be missed") { !ClusterRelay.shared.isOnline(self.other) }
        let epoch = try XCTUnwrap(ClusterHost.shared.withKernel { $0.session(id.uuidString).epoch }), row = TabPlacements.away(id)?.row ?? [:]
        for (n, bad) in ["-1", "18446744073709551615", "1e300"].enumerated() {
            let said = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(#"{"latestSeq":\#(bad)}"#.utf8)) as? [String: Any])
            ClusterRelay.shared.onRows?(other, [(id, epoch, row.merging(said) { $1 }.merging(["title": "row \(n)"]) { $1 })])
            try await wait("the row") { TabPlacements.away(id)?.row["title"] as? String == "row \(n)" }
            XCTAssertNil(TabPlacements.away(id)?.row["latestSeq"], "no client gets \(bad)")
        }
        // One that got into the list before is no reason to stop either.
        TabPlacements.updateAway(id) { $0.row["latestSeq"] = -1 }
        try await move(id, to: me)
        XCTAssertTrue(device.manager.sessions.contains { $0.id == id })
        XCTAssertLessThan(StateStore.shared.latestSeq(for: id), TabBundle.largestSeq)
        XCTAssertGreaterThan(StateStore.shared.latestSeq(for: id), TabBundle.seqLeap - 1, "control: past what clients may have seen")
        try Self.shared!.start()
        try await wait("the device to let go") { ClusterRelay.shared.isOnline(self.other) && !self.hostedThere(id) }
    }

    /// A device that only restarted goes on with its tab once the main device says it is still its own; an idle tab waits.
    func testADeviceThatRestartsInTimeKeepsItsTabs() async throws {
        let name = "again-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        let idle = try device.tab(in: try repository("idle-\(name)"))
        try await move(idle.id, to: other)
        let workdir = try await working(id, name, "Do the six steps inside for \(name)", copies: 0.2)
        try await wait("a step") { self.lines(workdir).count >= 1 }
        Self.shared!.kill()
        XCTAssertLessThan(lines(workdir).count, 6)
        try Self.shared!.start()
        try await wait("the end of the task there", seconds: 60) { self.lines(workdir) == (1...6).map { "step \($0)" } }
        XCTAssertTrue(sent("a", name).isEmpty)
        XCTAssertTrue(hostedThere(id) && hostedThere(idle.id))
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.session(idle.id.uuidString).deviceId }, other)
    }

    /// An idle tab waits for its device. Choosing this one brings it here from its last copy; a tab without one says so.
    func testAnIdleTabOfALostDeviceComesHomeOnlyWhenAsked() async throws {
        TabMoves.shared.graceSeconds = 0.5
        defer { TabMoves.shared.graceSeconds = 180 }
        let name = "idle-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id, none = try device.tab(in: try repository("none-\(name)"))
        try await move(id, to: other); try await move(none.id, to: other)
        let asked = Int64(Date().timeIntervalSince1970 * 1000) // The copy from its arrival isn't running either.
        _ = try await turn(id, "What do the notes say, \(name)?")
        try await wait("a copy after the turn") { self.ship(id).map { !$0.running && $0.at > asked } == true && self.ship(none.id) != nil && TabPlacements.away(id)?.row["isStreaming"] as? Bool == false }
        TabShips.remove(none.id, host: .shared)
        Self.shared!.kill()
        try await wait("the device to be missed") { !ClusterRelay.shared.isOnline(self.other) }
        try await Task.sleep(for: .seconds(2)) // check:allow-timer: well past the grace period
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.session(id.uuidString).deviceId }, other, "it waits")
        try await move(id, to: me)
        let back = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        XCTAssertTrue(back.messages.contains { $0.role == .assistant && $0.text.contains("All done") }, "with its conversation")
        do { try await TabMoves.shared.move(none.id, to: me); XCTFail("it came from nothing") } catch { XCTAssertEqual((error as? ClusterError)?.code, "no-copy", "\(error)") }
        try Self.shared!.start()
        try await wait("the device") { ClusterRelay.shared.isOnline(self.other) && !self.hostedThere(id) }
        XCTAssertTrue(hostedThere(none.id))
        try await move(none.id, to: me)
    }

    /// A tab that turns private leaves no copy anywhere else.
    func testATabThatTurnsPrivateTakesItsCopyBack() async throws {
        let name = "secret-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        try await move(id, to: other)
        try await wait("its copy") { self.ship(id) != nil }
        try await change(id, ["copies": 0.1, "pin": "It read Mail, which stays on this device."])
        try await post(id, "What do the notes say, \(name)?")
        try await wait("the copy to go") { self.ship(id) == nil }
        try await Task.sleep(for: .seconds(1)) // check:allow-timer: gives a copy that must not come the time to
        XCTAssertNil(ship(id))
        let epoch = ClusterHost.shared.withKernel { $0.session(id.uuidString).epoch } ?? 0
        let stale: [String: Any] = ["op": "begin", "id": id.uuidString, "epoch": epoch - 1]
        XCTAssertThrowsError(try TabShips.handle(.shared, relay: .shared, device: other, stale, now: 0)) { XCTAssertEqual(($0 as? ClusterError)?.code, "stale-session") }
        XCTAssertThrowsError(try TabShips.handle(.shared, relay: .shared, device: me, stale.merging(["epoch": epoch]) { $1 }, now: 0)) { XCTAssertEqual(($0 as? ClusterError)?.code, "stale-session") }
    }

    /// The Private switch alone, on an idle tab, takes the copy back; so does the second time.
    func testPrivateModeTakesTheCopyBackEachTime() async throws {
        let name = "switch-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        try await move(id, to: other)
        try await change(id, ["copies": 0.1])
        for round in 1...2 {
            try await wait("its copy, round \(round)") { self.ship(id) != nil }
            try await change(id, ["private": true])
            try await wait("the copy to go, round \(round)") { self.ship(id) == nil }
            try await change(id, ["private": false])
        }
        try await wait("its copy again") { self.ship(id) != nil }
    }

    /// What this Mac kept of a tab when it left: messages, saved steps, attachments, and its entry in the list.
    private func keptHere(_ id: UUID, _ text: String) throws -> [String] {
        var found: [String] = []
        if try StateStore.shared.loadMessages(sessionID: id).contains(where: { $0.text.contains(text) }) { found.append("messages") }
        if try !StateStore.shared.sessionEvents(sessionID: id).isEmpty { found.append("steps") }
        if FileManager.default.fileExists(atPath: CantripPaths.cache("remote-attachments").appendingPathComponent(id.uuidString).path) { found.append("attachments") }
        let list = try String(contentsOf: ClusterHost.shared.folder.appendingPathComponent("placed.json"), encoding: .utf8)
        let entry = (try JSONSerialization.jsonObject(with: Data(list.utf8)) as? [String: Any])?[id.uuidString]
        if "\(entry ?? "")\(TabPlacements.away(id)?.row ?? [:])".contains(text) { found.append("list") }
        return found
    }

    /// A tab with a turn of its own here, an attachment, and then on the other device.
    private func usedHere(_ name: String) async throws -> UUID {
        let tab = try device.tab(in: try repository(name)), id = tab.id
        _ = try await turn(id, "What do the notes say, \(name)?")
        try PrivateFile.write(Data("x".utf8), to: CantripPaths.cache("remote-attachments").appendingPathComponent(id.uuidString).appendingPathComponent("a.txt"))
        try await move(id, to: other)
        try await wait("its copy") { self.ship(id) != nil }
        XCTAssertEqual(try keptHere(id, name), ["messages", "steps", "attachments", "list"], "control: all of it is here")
        return id
    }

    /// The Private switch leaves nothing of the conversation on the main device, not even what was said here before the tab left.
    /// A tab that only read private data keeps that: it is what the tab was before.
    func testATabThatTurnsPrivateLeavesNothingOnTheMainDevice() async throws {
        let name = "nothing-\(UUID().uuidString.prefix(6))", id = try await usedHere(name)
        let pinned = try await usedHere("pin-\(name)")
        try await change(pinned, ["copies": 0.1, "pin": "It read Mail, which stays on this device."])
        try await post(pinned, "What do the notes say, pin-\(name)?")
        try await wait("the pinned tab's copy to go") { self.ship(pinned) == nil }
        try await change(id, ["private": true]) // No message, no step.
        try await wait("all of it to go", seconds: 10) { try self.ship(id) == nil && self.keptHere(id, name).isEmpty }
        try await Task.sleep(for: .seconds(1)) // check:allow-timer: gives a late row or copy the time to come
        XCTAssertEqual(try keptHere(id, name), [])
        XCTAssertNil(ship(id))
        let shown = try await row(id)
        XCTAssertEqual(shown?["title"] as? String, "Private tab")
        XCTAssertTrue(hostedThere(id), "the tab itself goes on there")
        XCTAssertEqual(try keptHere(pinned, "pin-\(name)").filter { $0 != "list" }, ["messages", "steps", "attachments"], "control")
        // No longer private, it comes home with what it has.
        try await change(id, ["private": false])
        try await wait("its copy again") { self.ship(id) != nil }
        try await wait("its own entry again") { TabPlacements.away(id)?.row["devicePin"] == nil }
        try await move(id, to: me)
        XCTAssertTrue(device.manager.sessions.contains { $0.id == id })
        XCTAssertTrue(try keptHere(id, name).contains("messages"))
    }

    /// Switched while the main device can't hear it, and restarted before it can: the removal still comes.
    func testAPrivateSwitchNobodyHeardIsMadeGoodAfterARestart() async throws {
        let name = "later-\(UUID().uuidString.prefix(6))", id = try await usedHere(name)
        defer { try? lose(nil) }
        try lose("drop")
        try await change(id, ["private": true])
        try await Task.sleep(for: .seconds(1)) // check:allow-timer: gives a removal that must not come the time to
        XCTAssertFalse(try keptHere(id, name).isEmpty, "control: nobody heard it")
        Self.shared!.kill()
        try lose(nil)
        try Self.shared!.start()
        try await wait("all of it to go") { try self.keptHere(id, name).isEmpty }
    }

    /// Switched where nobody hears it, and the tab goes on here from an older copy. When its device is back the tab here turns
    /// private too, before the old copy there goes. One that was switched off again stays as it is.
    func testAPrivateSwitchFromBeforeATakeOverIsPassedOn() async throws {
        TabMoves.shared.settleSeconds = 5
        defer { TabMoves.shared.settleSeconds = 60; try? lose(nil) }
        let name = "before-\(UUID().uuidString.prefix(6))", id = try await usedHere(name), off = try await usedHere("off-\(name)"), closed = try await usedHere("closed-\(name)")
        let file = there.appendingPathComponent("cantrip-xctest-home-b/Library/Application Support/Cantrip/cluster/sessions.json")
        func owed(_ id: UUID) -> Bool? { (try? PrivateFile.read(ClusterRunner.Saved.self, from: file))?.hosted[id.uuidString]?.owesRemoval }
        try lose("drop rows")
        for tab in [id, off, closed] { try await change(tab, ["private": true]) }
        try await change(off, ["private": false])
        try await wait("the switches to be written down there") { owed(id) == true && owed(off) == false && owed(closed) == true }
        Self.shared!.kill()
        try await wait("the device to be missed") { !ClusterRelay.shared.isOnline(self.other) }
        for tab in [id, off, closed] { try await move(tab, to: me) }
        let here = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        XCTAssertFalse(here.isPrivate, "control: nobody heard it")
        XCTAssertTrue(try keptHere(id, name).contains("messages"), "control")
        device.manager.close(closed)
        XCTAssertFalse(device.manager.sessions.contains { $0.id == closed })
        XCTAssertTrue(try keptHere(closed, name).contains("messages"), "control: it is in the history here")
        try lose(nil)
        try Self.shared!.start()
        try await wait("the device to let go") { [id, off, closed].allSatisfy { !self.hostedThere($0) } }
        XCTAssertTrue(here.isPrivate)
        XCTAssertTrue(here.tabActionError?.contains("Private was turned on") == true, "the user is told: \(here.tabActionError ?? "")")
        XCTAssertEqual(try keptHere(id, name), [])
        XCTAssertEqual(try keptHere(closed, name), [])
        XCTAssertEqual(device.manager.sessions.first { $0.id == off }?.isPrivate, false)
        XCTAssertTrue(try keptHere(off, "off-\(name)").contains("messages"))
        here.isPrivate = false
    }

    /// The main device kept a copy and its answer was lost. The tab may not leave its device from then on: that copy goes too.
    func testACopyWhoseAnswerWasLostGoesToo() async throws {
        let name = "unheard-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        defer { try? lose(nil) }
        try await move(id, to: other)
        try await change(id, ["copies": 0.1])
        try await wait("its copy") { self.ship(id) != nil }
        try await change(id, ["private": true])
        try await wait("the copy to go") { self.ship(id) == nil }
        try lose("ship!")
        // The next copy is due in a minute: a pin doesn't wait for that.
        try await change(id, ["copies": 60, "private": false])
        try await wait("a copy whose answer is lost") { self.ship(id) != nil }
        try await change(id, ["pin": "It read Mail, which stays on this device."])
        try await wait("that copy to go", seconds: 10) { self.ship(id) == nil }
    }

    /// Design section 16, phase 2, item 5, the clean way: the lid closes, and macOS sleeps only after the working tab went home at its next step. Nothing is lost.
    func testAClosingLidHandsTheTaskOverFirst() async throws {
        let name = "lid-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id, all = (1...6).map { "step \($0)" }
        let idle = try device.tab(in: try repository("idle-\(name)"))
        try await move(idle.id, to: other)
        let workdir = try await working(id, name, "Do the six steps for \(name)", copies: 60)
        try await wait("a step") { self.lines(workdir).count >= 1 }
        let slept = there.appendingPathComponent("slept"), began = Date()
        try? FileManager.default.removeItem(at: slept)
        try await change(id, ["sleep": DeviceSleep.seconds])
        try await wait("its leave to sleep") { FileManager.default.fileExists(atPath: slept.path) }
        let took = Date().timeIntervalSince(began)
        Self.shared!.sleep()
        defer { Self.shared!.wake() }
        XCTAssertEqual(try String(contentsOf: slept, encoding: .utf8), "0", "no working tab was left there")
        XCTAssertLessThan(took, 30, "macOS doesn't wait longer")
        let there = lines(workdir)
        XCTAssertLessThan(there.count, 6, "control: it was in the middle")
        try await wait("the end of the task here") { self.lines(folder.path) == all }
        XCTAssertTrue((sent("a", name).first?["prompt"] as? String)?.contains("\(there.count) steps are done") == true, "from its checkpoint, not from an older copy")
        let record = { ClusterHost.shared.withKernel { $0.intents(id.uuidString) } ?? [] }
        try await wait("the last result") { record().filter { $0.state == "done" }.count == 6 }
        XCTAssertEqual(Set(record().map(\.key)).count, 6, "each once")
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.session(idle.id.uuidString).deviceId }, other, "an idle tab waits for its device")
        Self.shared!.wake()
        try await wait("the device") { ClusterRelay.shared.isOnline(self.other) }
        XCTAssertEqual(lines(workdir), there)
        print(String(format: "TWO-DEVICES lid closed: handed over in %.1f s after step %d of 6; the rest ran here, each step once", took, there.count))
    }

    /// The forced way: the device sleeps in the middle of a step without a word. Its task goes on here from the last copy; awake again, it can't act for the tab.
    func testADeviceThatFallsAsleepLosesItsTask() async throws {
        (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (1, 1)
        defer { (TabMoves.shared.graceSeconds, TabMoves.shared.settleSeconds) = (180, 60) }
        let name = "asleep-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        let workdir = try await working(id, name, "Do the six steps for \(name)", copies: 0.2)
        // It sleeps between two steps. One that was asking for its next step would hear nothing in time, and end the turn over that.
        try await wait("a copy, and the steps it may do") { self.lines(workdir).count == 4 && self.ship(id)?.running == true }
        Self.shared!.sleep()
        defer { Self.shared!.wake() }
        let slept = Date(), there = lines(workdir)
        XCTAssertLessThan(there.count, 6)
        try await wait("the task to go on here", seconds: 62) { !self.sent("a", name).isEmpty }
        let took = Date().timeIntervalSince(slept)
        XCTAssertLessThan(took, TabMoves.shared.graceSeconds + 60)
        XCTAssertTrue(hostedThere(id), "control: it knows nothing yet")
        Self.shared!.wake()
        try await wait("its next action to be refused") { self.lines(workdir, "refused.txt").joined().contains("runs on another device now") }
        XCTAssertLessThanOrEqual(lines(workdir).count, there.count + 1, "at most the step it slept in")
        try await wait("the old device to let go") { !self.hostedThere(id) }
        let record = ClusterHost.shared.withKernel { $0.intents(id.uuidString) } ?? []
        XCTAssertEqual(record.filter { $0.deviceId == other }.count, Set(record.filter { $0.deviceId == other }.map(\.key)).count)
        XCTAssertLessThanOrEqual(record.filter { $0.deviceId == other }.count, there.count + 1, "nothing it tried after it woke is written down")
        print(String(format: "TWO-DEVICES asleep: went on here after %.1f s (grace %.0f s); awake again, its next action was refused", took, TabMoves.shared.graceSeconds))
    }

    /// Draining a device brings its tabs home, the working one at its next step, before it counts as drained.
    func testADrainedDeviceGivesUpItsTabs() async throws {
        let name = "drain-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), idle = try device.tab(in: try repository("idle-\(name)")), id = tab.id
        try await move(idle.id, to: other)
        _ = try await working(id, name, "Do the six steps for \(name)", copies: 60)
        _ = try await SettingsManifest.handle(["action": "cluster.drain.desk-b"], local: true)
        func state() -> String { (ClusterHost.shared.withKernel { $0.device(self.other)?.state.rawValue } ?? nil) ?? "" }
        XCTAssertEqual(state(), "draining")
        try await wait("both tabs here") { [id, idle.id].allSatisfy { i in self.device.manager.sessions.contains { $0.id == i } } }
        try await wait("the end of the task here") { self.lines(folder.path) == (1...6).map { "step \($0)" } }
        XCTAssertEqual(sent("b", name).count, 1); XCTAssertEqual(sent("a", name).count, 1)
        try await wait("the device to be drained") { ClusterHost.shared.withKernel { try? $0.tick(Int64(Date().timeIntervalSince1970 * 1000)) }; return state() == "drained" }
        _ = try await SettingsManifest.handle(["action": "cluster.uncordon.desk-b"], local: true)
        XCTAssertEqual(state(), "ready")
    }

    /// A device taken out of the cluster stops the tab it runs, which is this device's again.
    func testARemovedDeviceStopsItsTabs() async throws {
        let name = "removed-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        defer { Self.shared?.end(); Self.shared = nil } // The next test needs a cluster with two devices.
        let workdir = try await working(id, name, "Do the six steps for \(name)", copies: 60)
        try await wait("a step") { self.lines(workdir).count >= 1 }
        _ = try await SettingsManifest.handle(["action": "cluster.remove.desk-b"], local: true)
        try await wait("the device to hear it") { !FileManager.default.fileExists(atPath: self.there.appendingPathComponent("cantrip-xctest-home-b/Library/Application Support/Cantrip/cluster/membership.json").path) }
        try await wait("its tab to be its own") { !self.hostedThere(id) }
        let done = lines(workdir)
        Self.shared!.limit(nil) // Only the stop holds it now.
        try await Task.sleep(for: .seconds(3)) // check:allow-timer: gives a step that must not run the time to
        XCTAssertLessThan(lines(workdir).count, 6)
        XCTAssertLessThanOrEqual(lines(workdir).count, done.count + 1, "at most the step that ran ends")
        try await wait("the tab here") { self.device.manager.sessions.contains { $0.id == id } }
        XCTAssertNil(TabPlacements.away(id))
        XCTAssertGreaterThan(StateStore.shared.latestSeq(for: id), TabBundle.seqLeap, "past every number the device gave out")
        // It was the only other device, and its record still counts.
        let first = CantripHomeActionRequest(claudeTool: "Bash", input: ["command": ScriptedBackend.command(1)])
        let asks = await Task.detached { if case .ask = OutsideActions.gate(first, tab: id, label: "T", workdir: folder.path, .allow(by: "test")) { return true }; return false }.value
        XCTAssertTrue(asks)
        let record = (ClusterHost.shared.withKernel { $0.intents(id.uuidString) } ?? []).filter { $0.deviceId == other }
        XCTAssertFalse(record.isEmpty)
        XCTAssertTrue(record.allSatisfy { ["known", "unknown"].contains($0.state) }, "this device asks before any of it happens again: \(record.map(\.state))")
    }

    /// Steps that stay on the device ask nobody, so only the stop itself ends them.
    func testARemovedDeviceAlsoStopsWorkThatAsksNobody() async throws {
        let name = "inside-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        defer { Self.shared?.end(); Self.shared = nil } // The next test needs a cluster with two devices.
        let workdir = try await working(id, name, "Do the six steps inside, stoppable, for \(name)", copies: 60)
        _ = try await SettingsManifest.handle(["action": "cluster.remove.desk-b"], local: true)
        try await wait("its tab to be its own") { !self.hostedThere(id) }
        let done = lines(workdir)
        XCTAssertLessThan(done.count, 5, "control: it was in the middle")
        Self.shared!.limit(nil) // Only the stop holds it now.
        try await Task.sleep(for: .seconds(3)) // check:allow-timer: gives steps that must not run the time to
        XCTAssertLessThanOrEqual(lines(workdir).count, done.count + 1, "at most the step that ran ends")
    }

    /// Removed while it was off, in the middle of a turn: started again, it hears of it and goes on with nothing.
    func testADeviceRemovedWhileItWasOffGoesOnWithNothing() async throws {
        let name = "gone-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        defer { Self.shared?.end(); Self.shared = nil } // The next test needs a cluster with two devices.
        let workdir = try await working(id, name, "Do the six steps for \(name)", copies: 60)
        try await wait("a step") { self.lines(workdir).count >= 1 }
        Self.shared!.kill()
        let done = lines(workdir), asked = sent("b", name).count
        XCTAssertLessThan(done.count, 6, "control: it was in the middle")
        _ = try await SettingsManifest.handle(["action": "cluster.remove.desk-b"], local: true)
        XCTAssertTrue(hostedThere(id), "control: it doesn't know yet")
        try Self.shared!.start()
        let membership = there.appendingPathComponent("cantrip-xctest-home-b/Library/Application Support/Cantrip/cluster/membership.json").path
        try await wait("the device to hear it") { !FileManager.default.fileExists(atPath: membership) }
        try await wait("its tab to be its own") { !self.hostedThere(id) }
        try await Task.sleep(for: .seconds(3)) // check:allow-timer: gives a run that must not start the time to
        XCTAssertEqual(lines(workdir), done, "no step more")
        XCTAssertEqual(sent("b", name).count, asked, "its interrupted turn didn't go on")
        XCTAssertTrue(lines(workdir, "refused.txt").isEmpty, "it didn't even try")
        XCTAssertTrue(device.manager.sessions.contains { $0.id == id }, "the tab is the main device's again")
    }

    /// A member can't start work here: a run nobody asked for through this device waits for Continue.
    func testARunOnlyTheMemberKnowsWaitsAtHome() async throws {
        let name = "own-\(UUID().uuidString.prefix(6))", tab = try device.tab(in: try repository(name)), id = tab.id
        try await move(id, to: other)
        Self.shared!.limit(4)
        try await change(id, ["send": "Do the six steps for \(name)"])
        try await wait("its first step there") { try await self.row(id)?["isStreaming"] as? Bool == true }
        try await move(id, to: me)
        let back = try XCTUnwrap(device.manager.sessions.first { $0.id == id })
        try await Task.sleep(for: .milliseconds(800)) // check:allow-timer: gives a run that must not start the time to
        XCTAssertFalse(back.isStreaming)
        XCTAssertTrue(sent("a", name).isEmpty)
        XCTAssertFalse(back.continuableMessageIDs.isEmpty, "the user can continue it")
        back.resumeInterrupted()
        try await wait("Continue") { !self.sent("a", name).isEmpty }
    }

    /// A move that fails after the tab stopped, and one called off before: the task goes on here.
    func testAWorkingTabGoesOnHereWhenItsMoveComesToNothing() async throws {
        let name = "stays-\(UUID().uuidString.prefix(6))", folder = try repository(name), tab = try device.tab(in: folder), id = tab.id
        func steps() -> [String] { ((try? String(contentsOf: folder.appendingPathComponent("steps.txt"), encoding: .utf8)) ?? "").split(separator: "\n").map(String.init) }
        let all = (1...6).map { "step \($0)" }
        try ("token = \"" + "ghp_" + String(repeating: "aB3dE5", count: 6) + "\"\n").write(to: folder.appendingPathComponent("notes.txt"), atomically: true, encoding: .utf8)
        Self.shared!.limit(4, on: "a")
        try await post(id, "Do the six steps for \(name)")
        try await wait("its first step") { steps().count >= 1 }
        do { try await TabMoves.shared.move(id, to: other); XCTFail("it moved") } catch { XCTAssertEqual((error as? ClusterError)?.code, "secret", "\(error)") }
        Self.shared!.limit(nil, on: "a")
        try await wait("the end of the task") { steps() == all }
        XCTAssertEqual(sent("a", name).count, 2, "it stopped, and went on from its checkpoint")
        try await wait("the turn's end") { !tab.isStreaming }

        try FileManager.default.removeItem(at: folder.appendingPathComponent("steps.txt"))
        Self.shared!.limit(4, on: "a")
        try await post(id, "Do the six steps, off-\(name)")
        try await wait("its first step") { steps().count >= 1 }
        try TabMoves.shared.start(id, to: other)
        try await wait("the wait for its next step") { tab.moveStop != nil }
        let offered = try await request("GET", "sessions/\(id.uuidString)/placement").json
        XCTAssertEqual(offered["canStay"] as? Bool, true, "clients offer to keep it: \(offered)")
        let stay = try await request("POST", "sessions/\(id.uuidString)/placement", ["deviceID": me])
        XCTAssertEqual(stay.status, 202)
        Self.shared!.limit(nil, on: "a")
        try await wait("the end of the task") { steps() == all }
        XCTAssertTrue(device.manager.sessions.contains { $0.id == id })
        XCTAssertFalse(tab.childMergeHold)
        try await wait("no word of a move") { try await self.row(id)?["device"] == nil }
    }

    /// What someone sends on this Mac while the tab is on its way arrives there, once.
    func testAMessageSentDuringTheMoveGoesWithTheTab() async throws {
        let tab = try device.tab(in: try repository("late"))
        let move = Task { try await TabMoves.shared.move(tab.id, to: other) }
        while !tab.childMergeHold, tab.queued.isEmpty { try await Task.sleep(for: .milliseconds(1)) } // check:allow-timer: waits for the tab to be held
        let refused = try await request("POST", "sessions/\(tab.id.uuidString)/messages", ["text": "From a phone"])
        XCTAssertEqual(refused.status, 409)
        XCTAssertEqual(refused.json["error"] as? String, "This tab is moving to desk-b. Try again in a moment.")
        if tab.childMergeHold { tab.enqueue("Sent on the way", includesAmbientContext: false) }
        try await move.value
        try await wait("the message to run there") { ScriptedBackend.prompts(self.there.appendingPathComponent("prompts.jsonl")).contains { $0["user"] as? String == "Sent on the way" } }
        XCTAssertTrue(ScriptedBackend.prompts(dir.appendingPathComponent("a/prompts.jsonl")).allSatisfy { $0["user"] as? String != "Sent on the way" })
    }

    /// Cantrip restarts on the coordinator: the tab is still listed where it was and still runs there.
    func testAPlacedTabSurvivesTheCoordinatorsRestart() async throws {
        let tab = try device.tab(in: try repository("restart"))
        try tab.updateTab(name: "Kept")
        try await move(tab.id, to: other)
        try await wait("its own row") { try await self.row(tab.id)?["customTitle"] as? String == "Kept" }
        TabPlacements.setAway([:]) // What a new process starts with.
        ClusterRunner.loadPlacements()
        XCTAssertNotNil(TabPlacements.hasLeft(tab.id), "its old copy doesn't open here")
        TabMoves.shared.restorePlaced()
        // Read in the same main-thread turn, so nothing the device sends later can correct it.
        XCTAssertEqual(TabPlacements.away(tab.id)?.online, ClusterRelay.shared.isOnline(other), "a connected device isn't shown as offline")
        XCTAssertTrue(ClusterRelay.shared.isOnline(other), "control: it is connected")
        let row = try await row(tab.id)
        XCTAssertEqual(row?["customTitle"] as? String, "Kept")
        try await wait("the other device") { (try await self.row(tab.id)?["device"] as? [String: Any])?["online"] as? Bool == true }
        _ = try await turn(tab.id, "After the restart")
        XCTAssertEqual(ScriptedBackend.prompts(there.appendingPathComponent("prompts.jsonl")).last?["user"] as? String, "After the restart")

        // Closing it brings its history home.
        let closed = try await request("POST", "sessions/\(tab.id.uuidString)/close")
        XCTAssertEqual(closed.status, 200, "\(closed.json)")
        XCTAssertNil(TabPlacements.away(tab.id))
        XCTAssertFalse(device.manager.sessions.contains { $0.id == tab.id })
        XCTAssertEqual(try StateStore.shared.loadMessages(sessionID: tab.id).filter { $0.role == .user }.map(\.text), ["After the restart"])
    }

    /// Every part of this app that looks tabs up in its own list also knows the ones another device runs.
    func testAPlacedTabShowsInEveryPartOfTheApp() async throws {
        let tab = try device.tab(in: try repository("surfaces")), asker = try device.tab(in: try repository("asker")), id = tab.id
        try tab.updateTab(name: "Placed tab")
        _ = try await turn(id, "Read them for the list")
        func ready() async throws -> [String: Any]? { (try await request("GET", "ready").json["sessions"] as? [[String: Any]])?.first { $0["id"] as? String == id.uuidString } }
        func live() async throws -> [String: Any]? { (try await request("GET", "live-status").json["tabs"] as? [[String: Any]])?.first { $0["id"] as? String == id.uuidString } }
        let control = HostControl(manager: device.manager)
        func cli(_ action: String, _ more: [String: Any] = [:], caller: String = "terminal") async throws -> [String: Any] {
            let run = try XCTUnwrap(control.relay(["command": "tab", "action": action, "id": String(id.uuidString.prefix(8)), "_verifiedCaller": caller].merging(more) { $1 }), "\(action) stayed here")
            return await run()
        }
        XCTAssertNil(control.relay(["command": "tab", "action": "read", "id": id.uuidString]), "control: a tab here is answered here")
        XCTAssertFalse(AwayTabs.all.contains { $0.id == id })
        try await move(id, to: other)
        try await wait("its own row") { try await self.row(id)?["customTitle"] as? String == "Placed tab" }
        XCTAssertFalse(device.manager.sessions.contains { $0.id == id }, "control: none of this comes from a copy here")

        let isReady = try await ready()
        XCTAssertEqual((isReady?["device"] as? [String: Any])?["name"] as? String, "desk-b")
        // The row remembered here is shown until that device sends its own, which says how the last turn ended.
        try await wait("live status, with how its last turn ended") {
            let row = try await live()
            return row?["title"] as? String == "Placed tab" && row?["state"] as? String == "done"
        }
        let pill = try XCTUnwrap(AwayTabs.all.first { $0.id == id })
        XCTAssertEqual([pill.title, pill.deviceName, pill.state], ["Placed tab", "desk-b", "idle"])

        let suggested = try XCTUnwrap(TabMentions.candidates(for: asker, in: device.manager).first { $0.id == id })
        XCTAssertTrue(suggested.detail.contains("On desk-b"), suggested.detail)
        let note = try XCTUnwrap(TabMentions.notes(for: asker, prompt: "See \(TabMentions.token(label: "Placed tab", id: id))", manager: device.manager))
        XCTAssertTrue(note.contains("open on desk-b"), note)

        XCTAssertTrue(TabInsight.list(manager: device.manager).contains("\(id.uuidString) “Placed tab” (idle); on desk-b"))
        let read = try await cli("read")
        XCTAssertTrue((read["text"] as? String)?.hasPrefix("Runs on desk-b.\n") == true && (read["text"] as? String)?.contains("Read them for the list") == true, "\(read)")
        let paused = try await cli("pause"), resumed = try await cli("resume"), model = try await cli("model"), steered = try await cli("steer", ["message": "Go on"])
        XCTAssertEqual(paused["paused"] as? Bool, true, "\(paused)")
        XCTAssertEqual(resumed["tabID"] as? String, id.uuidString, "\(resumed)")
        XCTAssertNil(model["error"], "\(model)")
        XCTAssertTrue((steered["error"] as? String)?.contains("is idle right now") == true, "that device's own answer: \(steered)")
        let asked = try await cli("ask", ["question": "Is it done?"])
        let question = try XCTUnwrap(asked["askID"] as? String, "\(asked)")
        func answer(_ id: String) async throws -> [String: Any] {
            var last: [String: Any] = [:]
            try await wait("an answer") {
                last = control.relay(["command": "tab", "action": "reply", "askID": id]) == nil ? control.handle(["command": "tab", "action": "reply", "askID": id, "_verifiedCaller": "terminal"])
                    : try await XCTUnwrapAsync(control.relay(["command": "tab", "action": "reply", "askID": id]))()
                return last["done"] as? Bool == true || last["askID"] == nil
            }
            return last
        }
        let reply = try await answer(question)
        XCTAssertEqual(reply["askID"] as? String, question, "\(reply)")
        // The copy that answers there may use no tool, and says nothing after it used one.
        XCTAssertEqual(reply["reply"] as? String, "A read was refused.", "\(reply)")
        let second = try await cli("ask", ["question": "Please use a tool anyway"])
        let sly = try await answer(try XCTUnwrap(second["askID"] as? String, "\(second)"))
        XCTAssertEqual(sly["status"] as? String, "failed", "\(sly)")
        XCTAssertFalse("\(sly)".contains("marigold"), "\(sly)")
        let near = try await answer(try XCTUnwrap(control.handle(["command": "tab", "action": "ask", "id": asker.id.uuidString, "question": "Please use a tool anyway", "_verifiedCaller": "terminal"])["askID"] as? String))
        XCTAssertEqual(near["reply"] as? String, "The file says: marigold.", "control: a tab here may look: \(near)")
        let background = try await cli("ask", ["question": "Is it done?", "from": ChatSession.cantripHomeBackgroundID.uuidString], caller: ChatSession.cantripHomeBackgroundID.uuidString)
        XCTAssertTrue((background["error"] as? String)?.contains("background runs don't ask") == true, "\(background)")
        // Who may ask is this device's rule, and nothing is sent when they may not.
        let other = try await cli("pause", ["from": asker.id.uuidString], caller: asker.id.uuidString), familiar = try await cli("read", ["from": ChatSession.familiarID.uuidString], caller: ChatSession.familiarID.uuidString)
        XCTAssertTrue((other["error"] as? String)?.hasPrefix("Only Cantrip Home") == true, "\(other)")
        XCTAssertTrue((familiar["error"] as? String)?.contains("firewall") == true, "\(familiar)")
        // What a tab read in Mail there never enters an agent's context here.
        try await change(id, ["pin": "It used Mail, which stays on this device."])
        for (action, more) in [("read", [:]), ("ask", ["question": "What was in the mail?"])] as [(String, [String: Any])] {
            let refused = try await cli(action, more)
            XCTAssertTrue((refused["error"] as? String)?.hasPrefix("It used Mail") == true && refused["text"] == nil, "\(action): \(refused)")
        }
        let late = try await XCTUnwrapAsync(control.relay(["command": "tab", "action": "reply", "askID": question]))()
        XCTAssertTrue((late["error"] as? String)?.hasPrefix("It used Mail") == true, "\(late)")
        if let path = ProcessInfo.processInfo.environment["CANTRIP_TWO_DEVICES_PILL"] {
            let view = LauncherView(manager: device.manager, onDismiss: {}).awayPill(pill).padding(8)
            let image = ImageRenderer(content: view); image.scale = 3
            try image.nsImage?.tiffRepresentation.flatMap { NSBitmapImageRep(data: $0)?.representation(using: .png, properties: [:]) }?.write(to: URL(fileURLWithPath: path))
        }
        print("TWO-DEVICES surfaces: ready, live status, panel, mentions, tab list/read/pause/resume/model/steer/ask/reply")
    }

    /// An action card a tab raised on another device is listed here, and only that device's own proof approves it.
    func testAnApprovalRaisedOnTheOtherDeviceIsListedHereAndDecidedThere() async throws {
        let tab = try device.tab(in: try repository("cards")), id = tab.id
        func cards() async throws -> [[String: Any]] { (try await request("GET", "actions/open").json["actions"] as? [[String: Any]] ?? []).filter { $0["originSessionID"] as? String == id.uuidString } }
        try await move(id, to: other)
        let before = try await cards(), revision = try await request("GET", "sessions").json["approvalsRevision"] as? String
        XCTAssertTrue(before.isEmpty)
        try await change(id, ["card": "Water the plants"])
        try await wait("the card") { try await !cards().isEmpty }
        let card = try await XCTUnwrapAsync(try await cards().first), cardID = try XCTUnwrap(card["id"] as? String)
        XCTAssertEqual((card["device"] as? [String: Any])?["name"] as? String, "desk-b")
        XCTAssertTrue((card["originTitle"] as? String)?.hasSuffix(" on desk-b") == true)
        XCTAssertNil(card["approvalNonce"])
        try await wait("the new revision") { try await self.request("GET", "sessions").json["approvalsRevision"] as? String != revision }
        XCTAssertNil(ActionBroker.shared.card(id: try XCTUnwrap(UUID(uuidString: cardID))), "control: this device has no such card")

        let digest = try XCTUnwrap(card["payloadDigest"] as? String), version = try XCTUnwrap(card["revision"] as? Int)
        let bare = try await request("POST", "actions/\(cardID)/approve", ["revision": version, "payloadDigest": digest])
        XCTAssertEqual(bare.status, 403); XCTAssertEqual(bare.json["code"] as? String, "needs-proof")
        let forged = try await request("POST", "actions/\(cardID)/approve", ["revision": version, "payloadDigest": digest, "proof": ["signerId": "someone", "signature": "AAAA", "nonce": "AAAA"]])
        XCTAssertGreaterThanOrEqual(forged.status, 400, "\(forged)")
        let challenge = try await request("POST", "actions/\(cardID)/challenge", ["signerId": "someone"])
        XCTAssertEqual(challenge.status, 200, "\(challenge)")
        XCTAssertNotEqual(challenge.json["host"] as? String, try ClusterHost.shared.deviceKey().publicKey, "a proof is made for the device that runs it")
        let still = try await cards()
        XCTAssertEqual(still.count, 1, "nothing approved it")
        // A device that sends the ID of a card raised here doesn't get that card's requests.
        let mine = try device.tab(in: try repository("own-card"))
        let own = try ActionBroker.shared.propose(ActionBrokerProposal(kind: .reminderCreate, title: nil, payload: ActionBrokerPayload(title: "Raised here"), expiresInMinutes: nil), attachTo: mine)
        ClusterRelay.shared.onCards?(other, [card, card.merging(["id": own.id.uuidString]) { $1 }])
        try await Task.sleep(for: .milliseconds(200)) // check:allow-timer: the report is handled on the main actor
        XCTAssertNil(AwayTabs.cardOwner("/api/v1/actions/\(own.id.uuidString)/approve"))
        XCTAssertEqual(AwayTabs.cardOwner("/api/v1/actions/\(cardID)/approve")?.tab, id, "control: its own card still goes there")
        let cancelled = try await request("POST", "actions/\(cardID)/cancel", [:])
        XCTAssertEqual(cancelled.status, 200, "\(cancelled)")
        try await wait("the card to go") { try await cards().isEmpty }
        let after = try await request("GET", "sessions").json["approvalsRevision"] as? String
        XCTAssertEqual(after?.contains("."), false, "no other device has a card open: this one's own revision again")
        print("TWO-DEVICES approvals: listed here, refused without that device's proof, cancelled there")
    }

    /// A question a tab asks on another device is listed here, answered at the tab's own route, and leaves.
    func testAQuestionAskedOnTheOtherDeviceIsListedHereAndAnsweredThere() async throws {
        let tab = try device.tab(in: try repository("question")), id = tab.id
        func waiting() async throws -> [[String: Any]] { (try await request("GET", "actions/open").json["prompts"] as? [[String: Any]] ?? []).filter { $0["sessionID"] as? String == id.uuidString } }
        try await move(id, to: other)
        try await change(id, ["question": "Which color?"])
        try await wait("the question") { try await !waiting().isEmpty }
        let prompt = try await XCTUnwrapAsync(try await waiting().first), promptID = try XCTUnwrap(prompt["id"] as? String)
        XCTAssertEqual((prompt["input"] as? [String: Any])?["title"] as? String, "Which color?")
        XCTAssertTrue((prompt["originTitle"] as? String)?.hasSuffix(" on desk-b") == true)
        XCTAssertTrue(device.manager.sessions.allSatisfy { $0.pendingInputs.isEmpty }, "control: nothing on this device asks")
        let answered = try await request("POST", "sessions/\(id.uuidString)/input/\(promptID)", ["decision": "submit", "text": "Blue"])
        XCTAssertEqual(answered.status, 200, "\(answered)")
        try await wait("the question to go") { try await waiting().isEmpty }
        print("TWO-DEVICES prompts: listed here, answered there")
    }

    private func XCTUnwrapAsync<T>(_ value: T?) async throws -> T { try XCTUnwrap(value) }
}
