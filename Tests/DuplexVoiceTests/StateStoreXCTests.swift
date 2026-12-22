import Foundation
import XCTest
@testable import Cantrip

final class StateStoreXCTests: XCTestCase {
    private func makeScratchDir(_ name: String) throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-state-test-\(name)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - 1. WAL Pragmas & PRAGMA user_version Migrations

    func testWALPragmasAndUserVersionMigrations() throws {
        let dir = try makeScratchDir("pragmas")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite")

        let store = try StateStore(url: dbURL)
        XCTAssertEqual(try store.database.pragmaString("journal_mode").lowercased(), "wal")
        XCTAssertEqual(try store.database.pragmaInt("synchronous"), 1, "synchronous=NORMAL (1)")
        XCTAssertEqual(try store.database.pragmaInt("foreign_keys"), 1, "foreign_keys=ON (1)")
        XCTAssertEqual(try store.database.schemaVersion(), StateDatabase.currentSchemaVersion)

        let perms = (try FileManager.default.attributesOfItem(atPath: dbURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(perms, 0o600)
        store.close()

        // Reopen is idempotent.
        let reopened = try StateStore(url: dbURL)
        XCTAssertEqual(try reopened.database.schemaVersion(), StateDatabase.currentSchemaVersion)
        // Future schema versions must fail safely instead of corrupting state.
        try reopened.database.execute("PRAGMA user_version = 999")
        reopened.close()

        XCTAssertThrowsError(try StateStore(url: dbURL)) { error in
            guard case StateDatabase.Failure.unsupportedFutureSchema(let found, _) = error else {
                XCTFail("Expected unsupportedFutureSchema, got \(error)")
                return
            }
            XCTAssertEqual(found, 999)
        }
    }

    // MARK: - 2. External Blob Offloading (> 64 KB) & Orphan Pruning

    func testLargeBlobOffloadingOver64KBAndPruning() throws {
        let dir = try makeScratchDir("blobs")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"))
        defer { store.close() }

        let sessionID = UUID()
        let bigText = String(repeating: "Large artifact payload line for blob offloading test.\n", count: 2_000) // ~108 KB
        XCTAssertGreaterThan(bigText.utf8.count, StateDatabase.blobInlineLimit)
        let msg = ChatMessage(role: .assistant, text: bigText)
        try store.saveMessages(sessionID: sessionID, messages: [msg], sessionTitle: "Blob test")

        // Verify SQLite row stores empty inline payload + non-null SHA-256 blob hash.
        var inlineLen = -1
        var blobHash: String?
        try store.database.query(
            "SELECT LENGTH(payload_json), payload_blob_hash FROM messages WHERE id = ?",
            [.text(msg.id.uuidString)]
        ) { row in
            inlineLen = Int(StateDatabase.columnInt64(row, 0))
            blobHash = StateDatabase.columnOptionalText(row, 1)
        }
        XCTAssertEqual(inlineLen, 0, "Payload > 64 KB must be offloaded out of SQLite inline column")
        let hash = try XCTUnwrap(blobHash)
        let blobFile = store.blobsDirectory.appendingPathComponent("\(String(hash.prefix(2)))/\(hash).blob")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blobFile.path))

        // Lossless round-trip read.
        let reloaded = try store.loadMessages(sessionID: sessionID)
        XCTAssertEqual(reloaded.count, 1)
        XCTAssertEqual(reloaded[0].text, bigText)

        // Replacing the oversized message with a compact message orphans the old blob until pruned.
        try store.saveMessages(
            sessionID: sessionID,
            messages: [ChatMessage(role: .assistant, text: "compact")],
            sessionTitle: "Blob test"
        )
        let pruned = try store.database.pruneUnreferencedBlobs()
        XCTAssertEqual(pruned, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: blobFile.path))

        // Deleting a session also scrubs any >64 KB blob files it owned, on the background queue.
        let msg2 = ChatMessage(role: .assistant, text: bigText + "-session-delete")
        try store.saveMessages(sessionID: sessionID, messages: [msg2], sessionTitle: "Blob test")
        var blobHash2: String?
        try store.database.query("SELECT payload_blob_hash FROM messages WHERE id = ?", [.text(msg2.id.uuidString)]) { row in
            blobHash2 = StateDatabase.columnOptionalText(row, 0)
        }
        let hash2 = try XCTUnwrap(blobHash2)
        let blobFile2 = store.blobsDirectory.appendingPathComponent("\(String(hash2.prefix(2)))/\(hash2).blob")
        XCTAssertTrue(FileManager.default.fileExists(atPath: blobFile2.path))
        try store.deleteSession(sessionID)
        store.waitForBackgroundMaintenance()
        XCTAssertFalse(FileManager.default.fileExists(atPath: blobFile2.path))
    }

    // MARK: - 3. Coalesced Streaming Writes & Immediate Boundary Flush

    func testCoalescedStreamingWritesAndBoundaryFlush() throws {
        let dir = try makeScratchDir("coalesce")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try StateStore(
            url: dir.appendingPathComponent("state.sqlite"),
            streamCoalesceInterval: 0.30
        )
        defer { store.close() }

        let sessionID = UUID()
        let runID = UUID()
        let msgID = UUID()
        let journal = try RunJournal(sessionID: sessionID, stateStore: store)

        var started = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .turnStarted)
        started.prompt = "Stream tokens"
        started.mode = .single
        try journal.append(started, durable: true)

        var msgStart = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .messageStarted)
        msgStart.messageID = msgID
        msgStart.role = "assistant"
        msgStart.text = ""
        try journal.append(msgStart, durable: false)

        // Stream 50 rapid deltas; they must coalesce rather than creating 50 SQLite WAL writes.
        var offset = 0
        var expectedText = ""
        for i in 0..<50 {
            let chunk = "tok\(i) "
            let seq = store.allocateSeq(for: sessionID)
            var out = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .output)
            out.messageID = msgID
            out.role = "assistant"
            out.text = chunk
            out.textOffset = offset
            try journal.append(out, durable: false, explicitSeq: seq)
            offset += chunk.count
            expectedText += chunk
        }

        // Before the 300ms window fires, SQLite should have 0 output rows (still coalescing in RAM).
        var outputRowsBeforeFlush = 0
        try store.database.query(
            "SELECT COUNT(*) FROM session_events WHERE session_id = ? AND kind = 'output'",
            [.text(sessionID.uuidString)]
        ) { row in
            outputRowsBeforeFlush = Int(StateDatabase.columnInt64(row, 0))
        }
        XCTAssertEqual(outputRowsBeforeFlush, 0, "Rapid deltas must coalesce instead of per-token SQLite writes")

        // Tool boundary immediately flushes all 50 deltas as ONE coalesced checkpoint before the tool row.
        var toolEv = RunJournal.Event(sessionID: sessionID, runID: runID, kind: .toolActivity)
        toolEv.messageID = msgID
        toolEv.activity = RunJournal.Activity(
            id: "tool-1", title: "Running test", toolName: "bash", state: "running",
            input: nil, output: nil, fileChanges: [], terminalCommand: nil, children: []
        )
        try journal.append(toolEv, durable: false)

        let events = try store.sessionEvents(sessionID: sessionID)
        let outputEvents = events.filter { $0.kind == "output" }
        XCTAssertEqual(outputEvents.count, 1, "50 streamed deltas must coalesce into 1 SQLite checkpoint row")
        XCTAssertEqual(outputEvents[0].sseEvent, "textDelta")
        XCTAssertLessThan(outputEvents[0].seq, events.first { $0.kind == "tool_activity" }!.seq)

        // Verify RunJournal recovery reconstructs the exact complete text.
        let recovered = journal.recoveryState()
        XCTAssertEqual(recovered?.activeRun?.messages.first?.text, expectedText)

        // Also verify timer-driven coalesced flush (without a tool boundary).
        let postChunk = "after-tool"
        let postSeq = store.allocateSeq(for: sessionID)
        store.bufferStreamedText(
            sessionID: sessionID,
            runID: runID,
            messageID: msgID,
            delta: postChunk,
            offset: offset,
            seq: postSeq
        )
        Thread.sleep(forTimeInterval: 0.45)
        var outputRowsAfterTimer = 0
        try store.database.query(
            "SELECT COUNT(*) FROM session_events WHERE session_id = ? AND kind = 'output'",
            [.text(sessionID.uuidString)]
        ) { row in
            outputRowsAfterTimer = Int(StateDatabase.columnInt64(row, 0))
        }
        XCTAssertEqual(outputRowsAfterTimer, 2, "Coalescing timer must flush pending streamed checkpoint within ~300ms")
    }

    // MARK: - 4. Crash/Restart Replay: Unified Monotonic `seq`, SSE `Last-Event-ID`, `?afterSeq=`, & `?afterMessageID=`

    @MainActor
    func testRestartSafeSSELastEventIDAndAfterSeqWithBackwardCompatAfterMessageID() async throws {
        let dir = try makeScratchDir("restart-replay")
        defer { try? FileManager.default.removeItem(at: dir) }
        let dbURL = dir.appendingPathComponent("state.sqlite")

        // Phase 1: Live host emits events through SQLite-backed broker + StateStore.
        let store1 = try StateStore(url: dbURL, streamCoalesceInterval: 0.05)
        let broker1 = RemoteSSEBroker(stateStore: store1)
        let sessionID = UUID()
        let runID = UUID()
        let msgID = UUID()

        let seq1 = broker1.publishTextDelta(
            sessionID: sessionID,
            messageID: msgID,
            delta: "First ",
            offset: 0,
            persistCoalescedRunID: runID
        )
        store1.flushStreamedText(for: sessionID)
        let seq2 = broker1.publishTextDelta(
            sessionID: sessionID,
            messageID: msgID,
            delta: "second!",
            offset: 6,
            persistCoalescedRunID: runID
        )
        let seq3 = broker1.publishStepDelta(
            sessionID: sessionID,
            messageID: msgID,
            activityID: "act-restart",
            title: "Compiled cleanly",
            toolName: "bash",
            state: "succeeded"
        )
        let seq4 = broker1.publishTurnComplete(
            sessionID: sessionID,
            messageID: msgID,
            outcome: "completed",
            isStreaming: false,
            queuedCount: 0
        )
        XCTAssertTrue(seq1 < seq2 && seq2 < seq3 && seq3 < seq4, "Per-session seq must be strictly monotonic")
        broker1.flushDurablePersistence()
        store1.flushAllStreamedText()
        store1.close()

        // Phase 2: Simulate full host restart — reopen SQLite from disk, fresh broker with EMPTY in-memory ring!
        let store2 = try StateStore(url: dbURL)
        defer { store2.close() }
        let restartedSeq = store2.latestSeq(for: sessionID)
        XCTAssertEqual(restartedSeq, seq4, "Monotonic seq must survive host restart")
        let nextSeq = store2.allocateSeq(for: sessionID)
        XCTAssertEqual(nextSeq, seq4 + 1, "Post-restart seq must continue strictly above pre-restart cursor")

        let broker2 = RemoteSSEBroker(stateStore: store2)
        broker2.keepaliveInterval = 10
        XCTAssertEqual(broker2.replayCount(for: sessionID), 0, "Fresh broker starts with empty in-memory ring")

        let manager = SessionManager()
        let chat = ChatSession(id: sessionID)
        chat.messages = [
            ChatMessage(role: .user, text: "Run build"),
            ChatMessage(id: msgID, role: .assistant, text: "First second!"),
        ]
        manager.sessions.append(chat)

        let server = RemoteControlServer(manager: manager, sseBroker: broker2)
        server.advertisesLANService = false
        let port = Int.random(in: 24_000...45_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        XCTAssertTrue(server.isHTTPListenerReady)

        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }

        // Reconnect with pre-restart Last-Event-ID = seq1 -> must replay seq2 (textDelta), seq3 (stepDelta), seq4 (turnComplete) from SQLite!
        let sseURL = URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(sessionID.uuidString)/events")!
        var sseReq = URLRequest(url: sseURL)
        sseReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        sseReq.setValue(String(seq1), forHTTPHeaderField: "Last-Event-ID")
        let (bytes, resp) = try await client.bytes(for: sseReq)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)

        var replayed: [(event: String, id: UInt64, data: String)] = []
        var curEvent = "message"
        var curID: UInt64 = 0
        var dataLines: [String] = []
        var lineBytes: [UInt8] = []
        for try await b in bytes {
            if b == 0x0A {
                let s = String(decoding: lineBytes, as: UTF8.self).trimmingCharacters(in: CharacterSet(charactersIn: "\r"))
                lineBytes.removeAll(keepingCapacity: true)
                if s.isEmpty {
                    if !dataLines.isEmpty {
                        replayed.append((curEvent, curID, dataLines.joined(separator: "\n")))
                        if curEvent == "turnComplete" { break }
                    }
                    curEvent = "message"
                    dataLines.removeAll(keepingCapacity: true)
                } else if s.hasPrefix("event:") {
                    curEvent = s.dropFirst(6).trimmingCharacters(in: .whitespaces)
                } else if s.hasPrefix("id:") {
                    curID = UInt64(s.dropFirst(3).trimmingCharacters(in: .whitespaces)) ?? 0
                } else if s.hasPrefix("data:") {
                    dataLines.append(s.dropFirst(5).trimmingCharacters(in: .whitespaces))
                }
            } else {
                lineBytes.append(b)
            }
        }
        let replayedNames = replayed.map(\.event)
        XCTAssertEqual(replayedNames, ["status", "textDelta", "stepDelta", "turnComplete"],
                       "Restarted host must replay missed durable events from SQLite in order")
        XCTAssertEqual(replayed.dropFirst().map(\.id), [seq2, seq3, seq4])

        // Verify HTTP `?afterSeq=` and backward-compatible `?afterMessageID=` against StateStore.shared session.
        let syncChat = ChatSession()
        let m1 = ChatMessage(role: .user, text: "Earlier prompt")
        let m2 = ChatMessage(role: .assistant, text: "Earlier reply")
        let m3 = ChatMessage(role: .user, text: "New prompt")
        let m4 = ChatMessage(role: .assistant, text: "New reply")
        syncChat.messages = [m1, m2]
        syncChat.persistTranscript()
        StateStore.shared.waitForTranscriptSaves()
        let cursorSeq = syncChat.latestSeq
        XCTAssertGreaterThan(cursorSeq, 0)

        syncChat.messages.append(contentsOf: [m3, m4])
        syncChat.persistTranscript()
        StateStore.shared.waitForTranscriptSaves()
        let afterNewSeq = syncChat.latestSeq
        XCTAssertGreaterThan(afterNewSeq, cursorSeq)
        manager.sessions.append(syncChat)

        func getJSON(_ path: String) async throws -> [String: Any] {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            let (data, r) = try await client.data(for: req)
            XCTAssertEqual((r as? HTTPURLResponse)?.statusCode, 200)
            return try XCTUnwrap(try JSONSerialization.jsonObject(with: data) as? [String: Any])
        }

        // The save runs behind the main thread; the state clients read takes its sequence number after it.
        let published = Date().addingTimeInterval(10)
        while server.mvccHub.currentSnapshot()?.sessionsByID[syncChat.id]?.latestSeq != afterNewSeq, Date() < published {
            try await Task.sleep(for: .milliseconds(10))
        }

        // 4a. ?afterSeq=cursorSeq returns incremental delta with new messages and events.
        let seqResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterSeq=\(cursorSeq)")
        let seqSession = try XCTUnwrap(seqResp["session"] as? [String: Any])
        XCTAssertEqual(seqSession["supportsSeqSync"] as? Bool, true)
        XCTAssertEqual(seqSession["isDelta"] as? Bool, true)
        XCTAssertEqual((seqSession["latestSeq"] as? NSNumber)?.uint64Value, afterNewSeq)
        let seqMsgs = try XCTUnwrap(seqSession["messages"] as? [[String: Any]])
        XCTAssertTrue(seqMsgs.contains { ($0["id"] as? String) == m4.id.uuidString })
        XCTAssertFalse(seqMsgs.contains { ($0["id"] as? String) == m1.id.uuidString }, "Delta must omit unchanged earlier messages")

        // 4b. ?afterSeq=afterNewSeq (caught up) returns empty delta messages cleanly WITHOUT deltaAnchorID
        // (regression: emitting deltaAnchorID on an empty delta caused installed clients to slice off m4).
        let caughtUpResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterSeq=\(afterNewSeq)&afterMessageID=\(m4.id.uuidString)")
        let caughtUpSession = try XCTUnwrap(caughtUpResp["session"] as? [String: Any])
        XCTAssertEqual(caughtUpSession["isDelta"] as? Bool, true)
        XCTAssertEqual((caughtUpSession["messages"] as? [[String: Any]])?.count, 0)
        XCTAssertNil(caughtUpSession["deltaAnchorID"], "Empty caught-up delta must NEVER emit deltaAnchorID")
        XCTAssertEqual(caughtUpSession["previousMessageID"] as? String, m4.id.uuidString)

        // 4b2. Self-healing: if a client is caught up on seq (`afterSeq == afterNewSeq`) but its
        // `afterMessageID` is behind the tail (`m3`, missing `m4`), host MUST return [m3, m4] so the
        // dropped response immediately reappears instead of looping on empty deltas.
        let healResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterSeq=\(afterNewSeq)&afterMessageID=\(m3.id.uuidString)")
        let healSession = try XCTUnwrap(healResp["session"] as? [String: Any])
        XCTAssertEqual(healSession["isDelta"] as? Bool, true)
        let healIDs = (healSession["messages"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        XCTAssertEqual(healIDs, [m3.id.uuidString, m4.id.uuidString], "Behind-tail afterMessageID must self-heal even when afterSeq == currentSeq")
        XCTAssertEqual(healSession["deltaAnchorID"] as? String, m3.id.uuidString)
        XCTAssertEqual(healSession["previousMessageID"] as? String, m2.id.uuidString)

        // 4b3. Unrecorded user prompt (`m3` had no session_events row, only `m4` did): combining
        // `afterSeq=cursorSeq&afterMessageID=m2` MUST include `m2`, `m3`, and `m4` (never skipping `m3`).
        let combinedResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterSeq=\(cursorSeq)&afterMessageID=\(m2.id.uuidString)")
        let combinedSession = try XCTUnwrap(combinedResp["session"] as? [String: Any])
        XCTAssertEqual(combinedSession["isDelta"] as? Bool, true)
        let combinedIDs = (combinedSession["messages"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        XCTAssertEqual(combinedIDs, [m2.id.uuidString, m3.id.uuidString, m4.id.uuidString])

        // 4b4. Unknown/deleted `afterMessageID` paired with valid `afterSeq` falls back to full recent page.
        let badAnchorResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterSeq=\(afterNewSeq)&afterMessageID=\(UUID().uuidString)")
        let badAnchorSession = try XCTUnwrap(badAnchorResp["session"] as? [String: Any])
        XCTAssertNil(badAnchorSession["isDelta"], "Unknown afterMessageID must force full page fallback")
        XCTAssertEqual((badAnchorSession["messages"] as? [[String: Any]])?.count, 4)

        // 4c. Backward compatibility: ?afterMessageID=m2.id (without afterSeq, e.g. TestFlight 100308) continues working identically.
        let legacyResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterMessageID=\(m2.id.uuidString)")
        let legacySession = try XCTUnwrap(legacyResp["session"] as? [String: Any])
        XCTAssertEqual(legacySession["isDelta"] as? Bool, true)
        XCTAssertEqual(legacySession["deltaAnchorID"] as? String, m2.id.uuidString)
        let legacyIDs = (legacySession["messages"] as? [[String: Any]])?.compactMap { $0["id"] as? String } ?? []
        XCTAssertEqual(legacyIDs, [m2.id.uuidString, m3.id.uuidString, m4.id.uuidString])

        // 4d. Future/invalid afterSeq falls back cleanly to full recent page (isDelta nil).
        let fallbackResp = try await getJSON("/api/v1/sessions/\(syncChat.id.uuidString)?history=recent&afterSeq=999999")
        let fallbackSession = try XCTUnwrap(fallbackResp["session"] as? [String: Any])
        XCTAssertNil(fallbackSession["isDelta"])
        XCTAssertEqual((fallbackSession["messages"] as? [[String: Any]])?.count, 4)
    }

    // MARK: - 5. FTS5 Search Across Messages, Workspace Records, and Plain-File Cantrip Memory

    func testFTS5SearchAcrossMessagesWorkspaceRecordsAndPlainFileMemory() throws {
        let dir = try makeScratchDir("fts5")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"))
        defer { store.close() }

        // 1) Chat messages
        let sid = UUID()
        try store.saveMessages(
            sessionID: sid,
            messages: [
                ChatMessage(role: .user, text: "How do we tune Metal shader precompilation on Apple Silicon?"),
                ChatMessage(role: .assistant, text: "Use binary archives and keep pipeline descriptors deterministic."),
            ],
            sessionTitle: "Metal Perf"
        )

        // 2) Home task + normalized workspace records
        let ws = CantripHomeTaskWorkspace(
            recordLabel: "Apartment",
            recordLabelPlural: "Apartments",
            icon: "building.2",
            fields: [
                CantripHomeTaskField(key: "name", label: "Name", kind: .text, required: true, options: nil),
                CantripHomeTaskField(key: "notes", label: "Notes", kind: .longText, required: false, options: nil),
            ],
            list: CantripHomeTaskListPresentation(titleField: "name", subtitleFields: [], badgeField: nil, dateField: nil),
            detailSections: [CantripHomeTaskDetailSection(title: nil, fields: ["name", "notes"])],
            records: [
                CantripHomeTaskRecord(values: ["name": "Greenpoint Loft", "notes": "Sunlit corner apartment near subway"]),
            ]
        )
        let task = CantripHomeTask(
            title: "NYC Apartments",
            prompt: "Track listings",
            schedule: CantripHomeSchedule(kind: .once, summary: "No schedule", timeZone: "America/New_York"),
            hasSchedule: false,
            workspace: ws
        )
        try store.saveTasks([task])

        // 3) Plain-file Cantrip Memory vault (must stay plain files on disk!)
        let vault = dir.appendingPathComponent("Cantrip Memory", isDirectory: true)
        let sessionsDir = vault.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)
        let noteURL = vault.appendingPathComponent("wal-notes.md")
        let noteBody = "# SQLite WAL Tuning\n\nEnabling WAL mode with synchronous NORMAL keeps concurrent reads fast.\n"
        try noteBody.write(to: noteURL, atomically: true, encoding: .utf8)

        let refresh1 = try store.refreshMemoryIndex(vault: vault)
        XCTAssertEqual(refresh1.indexed, 1)
        XCTAssertGreaterThan(refresh1.chunks, 0)
        // Second refresh with unchanged mtime/size is an incremental no-op.
        let refresh2 = try store.refreshMemoryIndex(vault: vault)
        XCTAssertEqual(refresh2.indexed, 0)
        XCTAssertEqual(try String(contentsOf: noteURL, encoding: .utf8), noteBody, "Plain-file memory note must never be modified or moved")

        // Cross-scope FTS5 searches
        let msgHits = try store.search(query: "binary archives pipeline", scopes: [.messages])
        XCTAssertEqual(msgHits.count, 1)
        XCTAssertEqual(msgHits[0].scope, .messages)
        XCTAssertEqual(msgHits[0].containerID, sid.uuidString)

        let recHits = try store.search(query: "Greenpoint subway", scopes: [.records])
        XCTAssertEqual(recHits.count, 1)
        XCTAssertEqual(recHits[0].scope, .records)
        XCTAssertEqual(recHits[0].containerID, task.id.uuidString)

        let memHits = try store.search(query: "WAL synchronous concurrent", scopes: [.memory])
        XCTAssertEqual(memHits.count, 1)
        XCTAssertEqual(memHits[0].scope, .memory)
        XCTAssertEqual(memHits[0].id, "wal-notes.md")

        // Safe punctuation handling never throws FTS5 syntax errors.
        let safeHits = try store.search(query: "\"WAL\" (mode): synchronous?!")
        XCTAssertFalse(safeHits.isEmpty)
        let safeMisses = try store.search(query: "\"WAL\" (mode): foo-bar?!")
        XCTAssertTrue(safeMisses.isEmpty)

        // Direct workspace records query (`cantrip records`).
        let queried = try store.queryWorkspaceRecords(taskID: task.id, textQuery: "Greenpoint")
        XCTAssertEqual(queried.count, 1)
        XCTAssertEqual(queried[0].values["name"], "Greenpoint Loft")
    }

    // MARK: - 6. Private & Private Local Non-Persistence Guarantees

    @MainActor
    func testPrivateAndPrivateLocalStrictExclusionFromSQLite() throws {
        let dir = try makeScratchDir("privacy")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"))
        defer { store.close() }

        // Direct writes for Private Local ID must be silently refused at the StateStore boundary.
        let plID = ChatSession.privateLocalID
        try store.ensureSessionRow(id: plID, title: "Private Local")
        try store.saveMessages(
            sessionID: plID,
            messages: [ChatMessage(role: .user, text: "Top secret medical detail xyz987")]
        )
        _ = try store.appendSessionEvent(
            sessionID: plID,
            runID: UUID(),
            kind: "turn_started",
            payloadData: Data(#"{"secret":"xyz987"}"#.utf8)
        )
        try store.upsertIdempotencyRow(StateStore.IdempotencyRow(
            sessionID: plID,
            clientMessageID: UUID(),
            requestDigest: "abc",
            messageID: UUID(),
            queued: false,
            acceptedAt: Date()
        ))

        XCTAssertFalse(store.sessionExists(plID))
        XCTAssertTrue(try store.loadMessages(sessionID: plID).isEmpty)
        XCTAssertTrue(try store.sessionEvents(sessionID: plID).isEmpty)
        XCTAssertTrue(try store.loadIdempotencyRows(since: .distantPast).isEmpty)
        XCTAssertTrue(try store.search(query: "xyz987").isEmpty)

        // Ephemeral `isPrivate` ChatSession scrubs SQLite immediately on activation and never persists.
        let chat = ChatSession()
        chat.messages = [ChatMessage(role: .user, text: "Before private toggle uniqueToken4411")]
        chat.persistTranscript()
        XCTAssertFalse(try StateStore.shared.search(query: "uniqueToken4411").isEmpty)

        chat.isPrivate = true
        XCTAssertFalse(StateStore.shared.sessionExists(chat.id))
        XCTAssertTrue(try StateStore.shared.loadMessages(sessionID: chat.id).isEmpty)
        XCTAssertTrue(try StateStore.shared.search(query: "uniqueToken4411").isEmpty)

        chat.messages.append(ChatMessage(role: .user, text: "While private secretToken7788"))
        chat.persistTranscript()
        XCTAssertFalse(StateStore.shared.sessionExists(chat.id))
        XCTAssertTrue(try StateStore.shared.search(query: "secretToken7788").isEmpty)
    }

    // MARK: - 7. Automatic JSON + RunJournal Migration with Timestamped Backup

    func testAutomaticLegacyMigrationPreservesDataAndCreatesBackup() throws {
        let dir = try makeScratchDir("migration")
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let homeDir = dir.appendingPathComponent("home", isDirectory: true)
        let chatsDir = dir.appendingPathComponent("chats", isDirectory: true)
        let runsDir = dir.appendingPathComponent("runs", isDirectory: true)
        for d in [homeDir, chatsDir, runsDir] {
            try fm.createDirectory(at: d, withIntermediateDirectories: true)
        }

        // Seed legacy tasks.json
        let ws = CantripHomeTaskWorkspace(
            recordLabel: "Item", recordLabelPlural: "Items", icon: "star",
            fields: [CantripHomeTaskField(key: "title", label: "Title", kind: .text, required: true, options: nil)],
            list: CantripHomeTaskListPresentation(titleField: "title", subtitleFields: [], badgeField: nil, dateField: nil),
            detailSections: [CantripHomeTaskDetailSection(title: nil, fields: ["title"])],
            records: [CantripHomeTaskRecord(values: ["title": "Legacy migrated tracker row"])]
        )
        let legacyTask = CantripHomeTask(
            title: "Migrated Tracker",
            prompt: "Check items",
            schedule: CantripHomeSchedule(kind: .once, summary: "No schedule", timeZone: "America/Los_Angeles"),
            hasSchedule: false,
            workspace: ws
        )
        try JSONEncoder().encode([legacyTask]).write(to: homeDir.appendingPathComponent("tasks.json"))

        // Seed legacy artifacts, background runs, background jobs, handoffs, idempotency
        let artifact = CantripHomeArtifact(
            title: "Report PDF", relativePath: "report.pdf", kind: "document",
            mimeType: "application/pdf", size: 4096, createdAt: Date(timeIntervalSince1970: 1_700_000_000)
        )
        try JSONEncoder().encode([artifact]).write(to: homeDir.appendingPathComponent("artifacts.json"))

        let bgRun = CantripHomeBackgroundRun(
            id: UUID(), kind: .task, label: "Migrated Tracker", taskID: legacyTask.id,
            startedAt: Date(timeIntervalSince1970: 1_700_000_100),
            finishedAt: Date(timeIntervalSince1970: 1_700_000_200),
            status: "succeeded", summary: "All clear"
        )
        try JSONEncoder().encode([bgRun]).write(to: homeDir.appendingPathComponent("background-runs.json"))

        let bgJob = CantripHomeBackgroundJob(
            id: UUID(), kind: .task, label: "Queued job", taskID: legacyTask.id,
            enqueuedAt: Date(timeIntervalSince1970: 1_700_000_300),
            dueAt: Date(timeIntervalSince1970: 1_700_000_400)
        )
        try JSONEncoder().encode([bgJob]).write(to: homeDir.appendingPathComponent("background-jobs.json"))

        let normalSessionID = UUID()
        let idemNormal = StateStore.IdempotencyRow(
            sessionID: normalSessionID, clientMessageID: UUID(), requestDigest: "digest-normal",
            messageID: UUID(), queued: false, acceptedAt: Date()
        )
        let idemPrivate = StateStore.IdempotencyRow(
            sessionID: ChatSession.privateLocalID, clientMessageID: UUID(), requestDigest: "digest-private",
            messageID: UUID(), queued: false, acceptedAt: Date()
        )
        try JSONEncoder().encode([idemNormal, idemPrivate]).write(to: dir.appendingPathComponent("remote-idempotency.json"))

        // Seed legacy chat transcript + Private Local transcript (which must NOT enter SQLite!)
        let legacyMsg = ChatMessage(role: .user, text: "Migrated conversation marker alpha991")
        try JSONEncoder().encode([legacyMsg]).write(to: chatsDir.appendingPathComponent("\(normalSessionID.uuidString).json"))
        let privateMsg = ChatMessage(role: .user, text: "Private local never migrate beta992")
        let privateChatURL = chatsDir.appendingPathComponent("\(ChatSession.privateLocalID.uuidString).json")
        try JSONEncoder().encode([privateMsg]).write(to: privateChatURL)

        // Seed legacy active RunJournal JSONL
        let legacyJournal = try RunJournal(sessionID: normalSessionID, directory: runsDir)
        let runID = UUID()
        var ev1 = RunJournal.Event(sessionID: normalSessionID, runID: runID, kind: .turnStarted)
        ev1.prompt = "Continue legacy work"
        ev1.mode = .single
        try legacyJournal.append(ev1, durable: true)
        var ev2 = RunJournal.Event(sessionID: normalSessionID, runID: runID, kind: .queueAdded)
        ev2.queueItem = RunJournal.QueueItem(id: UUID(), text: "Queued before upgrade", includesAmbientContext: false)
        try legacyJournal.append(ev2, durable: true)

        // Run automatic migration into fresh SQLite store.
        let store = try StateStore(url: dir.appendingPathComponent("state.sqlite"))
        defer { store.close() }
        let report = try StateMigration.migrateIfNeeded(store: store, cacheRoot: dir)
        XCTAssertFalse(report.alreadyMigrated)
        XCTAssertEqual(report.tasksMigrated, 1)
        XCTAssertEqual(report.workspaceRecordsMigrated, 1)
        XCTAssertEqual(report.artifactsMigrated, 1)
        XCTAssertEqual(report.backgroundRunsMigrated, 1)
        XCTAssertEqual(report.backgroundJobsMigrated, 1)
        XCTAssertEqual(report.sessionsMigrated, 1, "Private Local must be excluded from migration")
        XCTAssertEqual(report.messagesMigrated, 1)
        XCTAssertEqual(report.eventsMigrated, 2)
        XCTAssertEqual(report.idempotencyKeysMigrated, 1, "Private Local idempotency entry must be excluded")

        // Verify timestamped backup exists with copies of legacy files.
        let backupDir = try XCTUnwrap(report.backupDirectory)
        XCTAssertTrue(fm.fileExists(atPath: backupDir.appendingPathComponent("home/tasks.json").path))
        XCTAssertTrue(fm.fileExists(atPath: backupDir.appendingPathComponent("chats/\(normalSessionID.uuidString).json").path))
        XCTAssertTrue(fm.fileExists(atPath: backupDir.appendingPathComponent("runs/\(normalSessionID.uuidString).jsonl").path))
        XCTAssertTrue(fm.fileExists(atPath: privateChatURL.path), "Private Local JSON file must remain untouched")

        // Verify 100% migrated data + FTS5 + RunJournal replay + Private Local exclusion.
        XCTAssertEqual(try store.loadTasks().first?.workspace?.records.first?.values["title"], "Legacy migrated tracker row")
        XCTAssertEqual(try store.loadMessages(sessionID: normalSessionID).first?.text, "Migrated conversation marker alpha991")
        XCTAssertFalse(try store.search(query: "alpha991").isEmpty)
        XCTAssertFalse(try store.search(query: "Legacy migrated tracker").isEmpty)
        XCTAssertTrue(try store.search(query: "beta992").isEmpty, "Private Local must never enter SQLite FTS5")
        XCTAssertFalse(store.sessionExists(ChatSession.privateLocalID))

        let migratedEvents = RunJournal.loadSQLiteEvents(sessionID: normalSessionID, from: store)
        let recovered = RunJournal.recoveryState(from: migratedEvents)
        XCTAssertEqual(recovered?.activeRun?.prompt, "Continue legacy work")
        XCTAssertEqual(recovered?.queued.first?.text, "Queued before upgrade")
        XCTAssertGreaterThanOrEqual(store.latestSeq(for: normalSessionID), 2)

        // Idempotent second call.
        let second = try StateMigration.migrateIfNeeded(store: store, cacheRoot: dir)
        XCTAssertTrue(second.alreadyMigrated)
    }

    // MARK: - 8. Portable `cantrip export` / `cantrip import` Round-Trip & CLI Commands

    func testExportImportRoundTripAndCLI() throws {
        let dir = try makeScratchDir("portability")
        defer { try? FileManager.default.removeItem(at: dir) }
        let storeA = try StateStore(url: dir.appendingPathComponent("a/state.sqlite"))
        defer { storeA.close() }

        let sid = UUID()
        let bigBody = "Portable huge payload " + String(repeating: "z", count: 70_000)
        try storeA.saveMessages(
            sessionID: sid,
            messages: [
                ChatMessage(role: .user, text: "Export portable question omega553"),
                ChatMessage(role: .assistant, text: bigBody),
            ],
            sessionTitle: "Portable Tab"
        )
        let seq = try storeA.appendSessionEvent(
            sessionID: sid,
            runID: UUID(),
            kind: "turn_started",
            payloadData: Data(#"{"prompt":"Export portable question omega553"}"#.utf8),
            explicitSeq: 42
        )
        XCTAssertEqual(seq, 42)

        let ws = CantripHomeTaskWorkspace(
            recordLabel: "Book", recordLabelPlural: "Books", icon: "book",
            fields: [CantripHomeTaskField(key: "title", label: "Title", kind: .text, required: true, options: nil)],
            list: CantripHomeTaskListPresentation(titleField: "title", subtitleFields: [], badgeField: nil, dateField: nil),
            detailSections: [CantripHomeTaskDetailSection(title: nil, fields: ["title"])],
            records: [CantripHomeTaskRecord(values: ["title": "Designing Data-Intensive Applications"])]
        )
        let task = CantripHomeTask(
            title: "Reading List",
            prompt: "Track engineering books",
            schedule: CantripHomeSchedule(kind: .once, summary: "No schedule", timeZone: "UTC"),
            hasSchedule: false,
            workspace: ws
        )
        try storeA.saveTasks([task])
        try storeA.upsertIdempotencyRow(StateStore.IdempotencyRow(
            sessionID: sid, clientMessageID: UUID(), requestDigest: "digest-42",
            messageID: UUID(), queued: false, acceptedAt: Date()
        ))

        let archiveURL = dir.appendingPathComponent("cantrip-export.json")
        let tasksCompatURL = dir.appendingPathComponent("tasks-compat.json")
        XCTAssertEqual(try StateCLI.runExport([archiveURL.path], store: storeA), 0)
        XCTAssertEqual(try StateCLI.runExport([tasksCompatURL.path, "--tasks-json"], store: storeA), 0)
        let compatDecoded = try JSONDecoder().decode([CantripHomeTask].self, from: Data(contentsOf: tasksCompatURL))
        XCTAssertEqual(compatDecoded.first?.workspace?.records.first?.values["title"], "Designing Data-Intensive Applications")

        // Import into brand-new machine store B.
        let storeB = try StateStore(url: dir.appendingPathComponent("b/state.sqlite"))
        defer { storeB.close() }
        XCTAssertEqual(try StateCLI.runImport([archiveURL.path, "--replace"], store: storeB), 0)

        let importedMessages = try storeB.loadMessages(sessionID: sid)
        XCTAssertEqual(importedMessages.count, 2)
        XCTAssertEqual(importedMessages[1].text, bigBody)
        XCTAssertEqual(storeB.latestSeq(for: sid), 42)
        XCTAssertEqual(storeB.allocateSeq(for: sid), 43, "Imported seq floor must remain strictly monotonic")
        XCTAssertEqual(try storeB.loadTasks().first?.workspace?.records.first?.values["title"],
                       "Designing Data-Intensive Applications")
        XCTAssertEqual(try storeB.loadIdempotencyRows(since: .distantPast).count, 1)

        // FTS5 search & CLI commands work immediately on imported store B.
        XCTAssertEqual(try storeB.search(query: "omega553", scopes: [.messages]).count, 1)
        XCTAssertEqual(try storeB.search(query: "Data Intensive", scopes: [.records]).count, 1)
        XCTAssertEqual(try StateCLI.runSearch(["omega553", "--no-refresh", "--json"], store: storeB), 0)
        XCTAssertEqual(try StateCLI.runRecords([task.id.uuidString, "--json"], store: storeB), 0)

        // Export file must carry strict owner-only 0600 permissions.
        let exportPerms = (try FileManager.default.attributesOfItem(atPath: archiveURL.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(exportPerms, 0o600)
    }

    // MARK: - 9. Security & Privacy Hardening Regression Tests

    @MainActor
    func testSecurityHardeningPrivateLocalSSERevocationRaceSecretRedactionAndSymlinkMigration() async throws {
        let dir = try makeScratchDir("security-hardening")
        defer { try? FileManager.default.removeItem(at: dir) }

        // (a) Private Local must never stream or buffer in RemoteSSEBroker and /events must return 404.
        let broker = RemoteSSEBroker(stateStore: .shared)
        XCTAssertEqual(broker.publishTextDelta(sessionID: ChatSession.privateLocalID, messageID: UUID(), delta: "local-only", offset: 0), 0)
        XCTAssertEqual(broker.publishStepDelta(sessionID: ChatSession.privateLocalID, messageID: UUID(), activityID: "a1", title: "Step", toolName: "tool", state: "running"), 0)
        XCTAssertEqual(broker.publishTurnComplete(sessionID: ChatSession.privateLocalID, messageID: UUID(), outcome: "completed", isStreaming: false, queuedCount: 0), 0)
        XCTAssertEqual(broker.replayCount(for: ChatSession.privateLocalID), 0)

        let manager = SessionManager()
        let plSession = manager.sessions.first(where: \.isLocalPrivate) ?? {
            let s = ChatSession(id: ChatSession.privateLocalID)
            manager.sessions.append(s)
            return s
        }()
        let server = RemoteControlServer(manager: manager, sseBroker: broker)
        server.advertisesLANService = false
        let port = Int.random(in: 24_000...45_000)
        let token = UUID().uuidString
        server.start(port: port, token: token, servesLAN: false)
        defer { server.stop() }
        let deadline = Date().addingTimeInterval(5)
        while !server.isHTTPListenerReady && Date() < deadline {
            try await Task.sleep(for: .milliseconds(25))
        }
        let client = URLSession(configuration: .ephemeral)
        defer { client.invalidateAndCancel() }

        var plSSE = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(plSession.id.uuidString)/events")!)
        plSSE.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (_, plSSEResp) = try await client.data(for: plSSE)
        XCTAssertEqual((plSSEResp as? HTTPURLResponse)?.statusCode, 404, "Private Local must reject SSE /events")

        var plSnapReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(plSession.id.uuidString)?history=recent")!)
        plSnapReq.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let (plSnapData, _) = try await client.data(for: plSnapReq)
        let plSnap = (try JSONSerialization.jsonObject(with: plSnapData) as? [String: Any])?["session"] as? [String: Any]
        XCTAssertEqual(plSnap?["supportsSSE"] as? Bool, false)
        XCTAssertEqual(plSnap?["supportsSeqSync"] as? Bool, false)

        // (b) Ephemeral `isPrivate = true` must never race with queued durable SSE writes.
        let chat = ChatSession()
        chat.messages = [ChatMessage(role: .user, text: "Soon to be private")]
        chat.persistTranscript()
        for i in 0..<25 {
            RemoteSSEBroker.shared.publishStepDelta(
                sessionID: chat.id,
                messageID: chat.messages[0].id,
                activityID: "race-\(i)",
                title: "Concurrent write \(i)",
                toolName: "bash",
                state: "running"
            )
        }
        RemoteSSEBroker.shared.publishTurnComplete(
            sessionID: chat.id,
            messageID: chat.messages[0].id,
            outcome: "completed",
            isStreaming: false,
            queuedCount: 0
        )
        chat.isPrivate = true
        // Late SSE emissions arriving AFTER private-mode activation must never allocate seq,
        // enter the in-memory replay ring, or persist to SQLite — even after unprivating later.
        XCTAssertEqual(RemoteSSEBroker.shared.publishTextDelta(
            sessionID: chat.id, messageID: chat.messages[0].id, delta: "late-private-leak", offset: 0
        ), 0)
        XCTAssertEqual(RemoteSSEBroker.shared.publishStepDelta(
            sessionID: chat.id, messageID: chat.messages[0].id, activityID: "late-step",
            title: "Late private step", toolName: "bash", state: "running"
        ), 0)
        XCTAssertEqual(RemoteSSEBroker.shared.publishTurnComplete(
            sessionID: chat.id, messageID: chat.messages[0].id, outcome: "completed",
            isStreaming: false, queuedCount: 0
        ), 0)
        RemoteSSEBroker.shared.flushDurablePersistence()
        StateStore.shared.flushAllStreamedText()
        XCTAssertEqual(RemoteSSEBroker.shared.replayCount(for: chat.id), 0, "Late private events must never enter SSE replay ring")
        XCTAssertFalse(StateStore.shared.sessionExists(chat.id), "Queued SSE persistence must never recreate a private session")
        XCTAssertTrue(try StateStore.shared.sessionEvents(sessionID: chat.id).isEmpty)

        // Unprivating later must still have zero replayed private-mode frames.
        chat.isPrivate = false
        XCTAssertEqual(RemoteSSEBroker.shared.replayCount(for: chat.id), 0)
        XCTAssertTrue(try StateStore.shared.sessionEvents(sessionID: chat.id).filter { $0.sseJSON?.contains("late-private-leak") == true }.isEmpty)

        // (c) Brokered secret values are redacted in messages, FTS5, external blobs, and exports.
        let secretValue = "cantrip-test-secret-value-99441122"
        SecretRedaction.update([(label: "TEST_API_KEY", value: secretValue)])
        defer { SecretRedaction.update([]) }

        let secStore = try StateStore(url: dir.appendingPathComponent("sec.sqlite"))
        defer { secStore.close() }
        let secSession = UUID()
        let bigWithSecret = "Leaked token: \(secretValue) " + String(repeating: "padding ", count: 10_000)
        try secStore.saveMessages(
            sessionID: secSession,
            messages: [ChatMessage(role: .assistant, text: bigWithSecret)],
            sessionTitle: "Redaction"
        )
        XCTAssertTrue(try secStore.search(query: "99441122").isEmpty, "Secret value must not appear in messages_fts")
        let loadedSec = try secStore.loadMessages(sessionID: secSession)
        XCTAssertFalse(loadedSec[0].text.contains(secretValue))
        XCTAssertTrue(loadedSec[0].text.contains("[secret:TEST_API_KEY]"))

        let secExport = dir.appendingPathComponent("sec-export.json")
        try StatePortability.export(from: secStore, to: secExport)
        let exportText = try String(contentsOf: secExport, encoding: .utf8)
        XCTAssertFalse(exportText.contains(secretValue), "Export archive must never contain raw brokered secret values")

        // (d) Migration must reject symlinked legacy files pointing outside cacheRoot and enforce 0600 on backups.
        let migCache = dir.appendingPathComponent("mig-cache", isDirectory: true)
        let migChats = migCache.appendingPathComponent("chats", isDirectory: true)
        let outsideFile = dir.appendingPathComponent("outside.json")
        try FileManager.default.createDirectory(at: migChats, withIntermediateDirectories: true)
        try JSONEncoder().encode([ChatMessage(role: .user, text: "outside-symlink-secret-5511")]).write(to: outsideFile)
        let symlinkID = UUID()
        let symlinkURL = migChats.appendingPathComponent("\(symlinkID.uuidString).json")
        try FileManager.default.createSymbolicLink(at: symlinkURL, withDestinationURL: outsideFile)
        let legitID = UUID()
        let legitURL = migChats.appendingPathComponent("\(legitID.uuidString).json")
        try JSONEncoder().encode([ChatMessage(role: .user, text: "legit-regular-message")]).write(to: legitURL)

        let migStore = try StateStore(url: migCache.appendingPathComponent("state.sqlite"))
        defer { migStore.close() }
        let migReport = try StateMigration.migrateIfNeeded(store: migStore, cacheRoot: migCache)
        XCTAssertEqual(migReport.sessionsMigrated, 1)
        XCTAssertFalse(migStore.sessionExists(symlinkID), "Symlinked legacy transcript must be ignored")
        XCTAssertTrue(try migStore.search(query: "5511").isEmpty)
        XCTAssertTrue(migStore.sessionExists(legitID))
        let backupLegit = try XCTUnwrap(migReport.backupDirectory).appendingPathComponent("chats/\(legitID.uuidString).json")
        let backupPerms = (try FileManager.default.attributesOfItem(atPath: backupLegit.path)[.posixPermissions] as? NSNumber)?.intValue
        XCTAssertEqual(backupPerms, 0o600, "Legacy backup files must have strict 0600 permissions")
    }
}
