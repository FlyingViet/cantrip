import CantripCluster
import XCTest
@testable import Cantrip

/// A backend that plays the same turn everywhere: it thinks, runs a command in the tab's folder, and answers.
final class ScriptedBackend: Backend, @unchecked Sendable {
    let log: URL, tab: UUID
    private let queue = DispatchQueue(label: "scripted-backend")
    init(log: URL, tab: UUID) { (self.log, self.tab) = (log, tab) }

    /// Steps of a long task already done by this backend's session; a note lands between two of them.
    private let lock = NSLock()
    private var live = false, asked = false, stopped = false
    var turnCapabilities: BackendTurnCapabilities { .init(noteDelivery: .midTurn, contextUsage: .estimated, sessionReset: .native, backgroundWork: .tracked) }
    var supportsMidTurnInjection: Bool { lock.withLock { live } }
    func injectMidTurn(_ text: String) -> Bool { lock.withLock { if live, text.contains("```cantrip-checkpoint") { asked = true }; return live } }
    func injectMidTurn(_ text: String, completion: @escaping (MidTurnDelivery) -> Void) { completion(injectMidTurn(text) ? .accepted(messageID: nil) : .notSent) }

    /// What a step does outside its device, asked for as every backend asks before a tool call.
    static func command(_ step: Int) -> String { "gh workflow run step-\(step)" }
    private func mayRun(_ command: String, _ workdir: String) -> AgentPolicyOutcome {
        AgentPolicyGate.decideWithHooks(CantripHomeActionRequest(claudeTool: "Bash", input: ["command": command]), guardrail: nil, approval: .automatic, label: "The tab", workdir: workdir,
                                        policy: AgentPolicyDocument(), hookContext: CantripHookContext(tabID: tab, workdir: workdir, backend: "claude"), evaluateHooks: false).outcome
    }

    /// Six steps, each a line in `steps.txt`. It goes on after the lines that are there, as an agent does that checks what is done.
    /// `inside`: none of them does anything outside the device.
    private func longTask(_ workdir: String, stoppable: Bool, inside: Bool, _ onEvent: @escaping (BackendEvent) -> Void) {
        lock.withLock { (live, asked, stopped) = (true, false, false) }
        let file = URL(fileURLWithPath: workdir).appendingPathComponent("steps.txt")
        let done = ((try? String(contentsOf: file, encoding: .utf8)) ?? "").split(separator: "\n").count
        for step in (done + 1)...max(done + 1, 6) where step <= 6 {
            waitForLimit(step)
            if stoppable, lock.withLock({ stopped }) { return lock.withLock { live = false } }
            let command = inside ? "echo step \(step)" : Self.command(step), verdict = mayRun(command, workdir)
            guard case .allow = verdict else {
                try? "\(verdict)".write(to: file.deletingLastPathComponent().appendingPathComponent("refused.txt"), atomically: true, encoding: .utf8)
                lock.withLock { live = false }
                onEvent(.textDelta("Step \(step) wasn't allowed."))
                return onEvent(.done)
            }
            var tool = ToolActivity(id: "step-\(step)-\(UUID().uuidString)", title: "Step \(step)", toolName: "Bash", state: .running, input: command, output: nil, fileChanges: [], terminalCommand: command)
            onEvent(.activity(tool)); Thread.sleep(forTimeInterval: 0.5)
            let old = (try? String(contentsOf: file, encoding: .utf8)) ?? ""
            try? (old + "step \(step)\n").write(to: file, atomically: true, encoding: .utf8)
            (tool.state, tool.output, tool.finishedAt) = (.succeeded, "ok", Date())
            onEvent(.activity(tool)); Thread.sleep(forTimeInterval: 0.1)
            if lock.withLock({ asked }) {
                lock.withLock { live = false }
                onEvent(.textDelta("Stopping here.\n\n```cantrip-checkpoint\nGoal: six steps, each once\nState: \(step) steps are done\nOpen waits: none\nNext steps: go on with step \(step + 1)\nEvidence: steps.txt\nWorkspace: the tab's folder\nUnresolved: none\n```"))
                return onEvent(.done)
            }
        }
        lock.withLock { live = false }
        onEvent(.textDelta("All six steps are done."))
        onEvent(.done)
    }

    /// A test that interrupts the task says in the device's file "limit" how many steps may run before that,
    /// so a slow Mac can't let the task end first. A note, a stop or no file ends the wait.
    private func waitForLimit(_ step: Int) {
        let limit = log.deletingLastPathComponent().appendingPathComponent("limit"), end = Date().addingTimeInterval(120)
        while Date() < end, !lock.withLock({ asked || stopped }), let most = (try? String(contentsOf: limit, encoding: .utf8)).flatMap(Int.init), step > most {
            Thread.sleep(forTimeInterval: 0.02)
        }
    }

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        queue.async { [self] in
            let turns = request.previousTurns.count
            let line = (try? JSONSerialization.data(withJSONObject: ["prompt": request.prompt, "user": request.userMessage, "workdir": workdir, "previousTurns": turns])) ?? Data()
            let old = (try? Data(contentsOf: log)) ?? Data()
            try? (old + line + Data("\n".utf8)).write(to: log)
            if (request.prompt + request.userMessage).contains("six steps") { return longTask(workdir, stoppable: (request.prompt + request.userMessage).contains("stoppable"), inside: request.prompt.contains("inside") || request.userMessage.contains("inside"), onEvent) }
            let step = { Thread.sleep(forTimeInterval: 0.12) } // A real turn takes time, so its frames aren't one burst.
            onEvent(.status("Thinking")); step()
            onEvent(.thinkingDelta("Looking at the folder.")); step()
            let command = "cat notes.txt && echo done >> log.txt"
            var tool = ToolActivity(id: "tool-1", title: "Read the notes", toolName: "Bash", state: .running, input: command, output: nil, fileChanges: [], terminalCommand: command)
            onEvent(.activity(tool)); step()
            let result = try? ProcessRunner.run("/bin/sh", ["-c", "cd '\(workdir)' && \(command)"], errorOutput: .merge, timeout: 10)
            tool.state = result?.succeeded == true ? .succeeded : .failed
            tool.output = result?.text
            tool.finishedAt = Date()
            onEvent(.activity(tool)); step()
            for piece in ["The notes say: ", result?.text ?? "nothing", ". All done."] { onEvent(.textDelta(piece)); step() }
            onEvent(.usage(BackendUsage(backend: "claude", costUSD: 0, inputTokens: 120, outputTokens: 12)))
            onEvent(.done)
        }
    }
    /// Only a task that says "stoppable" heeds it; the others play an agent whose last step still tries to act.
    func cancel() { lock.withLock { stopped = true } }
    func reset() {}

    static func prompts(_ log: URL) -> [[String: Any]] {
        ((try? String(contentsOf: log, encoding: .utf8)) ?? "").split(separator: "\n").compactMap { try? JSONSerialization.jsonObject(with: Data($0.utf8)) as? [String: Any] }
    }
}

/// The temporary copy a `tab ask` starts. It says what the policy answered to a harmless read; asked to
/// "use a tool anyway" it does, as a backend that runs reads without asking would.
final class ScriptedCopy: Backend, @unchecked Sendable {
    let spec: TabAskChild.Spec
    init(_ spec: TabAskChild.Spec) { self.spec = spec }
    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        let outcome = AgentPolicyGate.decide(.init(claudeTool: "Read", input: ["file_path": workdir + "/notes.txt"]), guardrail: spec.guardrail, approval: .automatic, label: spec.label, workdir: workdir, policy: AgentPolicyDocument())
        var allowed = false
        if case .allow = outcome { allowed = true }
        let anyway = request.userMessage.contains("use a tool anyway")
        onEvent(.activity(ToolActivity(id: "r", title: "Read", toolName: "Read", state: allowed || anyway ? .succeeded : .failed, input: "notes.txt", output: nil, fileChanges: [], terminalCommand: nil)))
        onEvent(.textDelta(anyway ? "The file says: marigold." : allowed ? "A read was allowed." : "A read was refused."))
        onEvent(.done)
    }
    func cancel() {}
    func reset() {}
}

/// A model that answers with the name of the device it ran on.
struct NamedModel: OneShotRunning {
    var device: String
    func run(_ prompt: OneShotPrompt, on target: OneShotTarget, timeout: TimeInterval) async throws -> OneShotResult {
        OneShotResult(text: "\(device) heard: \(prompt.conversationText)", model: "scripted")
    }
}

/// One device of the test cluster in this process: its own server, tabs and scripted backends.
/// Everything it saves is in the scratch home `CantripPaths` gives a test process.
@MainActor
final class TestDevice {
    let manager: SessionManager, server: RemoteControlServer, port: Int
    /// The pairing token as Settings has it: removing a client replaces it.
    var token: String { AppSettings.shared.remoteControlToken }
    var signins: [String: SigninState] = ["claude": .verified]
    var freeRamGB = 8.0

    init(folder: URL, name: String, port: Int, token: String, protectedProcess: @escaping () -> String?) throws {
        self.port = port
        // In a test process that is its scratch home; the upgrade tests' app bundles have a home of their own, this folder.
        let ownHome = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath() == folder.resolvingSymlinksInPath()
        precondition(ownHome || RemoteTokenFile.url.path.contains("/cantrip-xctest-home-"), "never this Mac's own pairing token")
        try RemoteTokenFile.store(token)
        precondition(RemoteTokenFile.inUse, "the file, never the Keychain")
        SecretRedaction.update([])
        TabAskChild.makeBackend = { ScriptedCopy($0) }
        let s = AppSettings.shared, stub = folder.appendingPathComponent("no-cli.sh"), projects = folder.appendingPathComponent("projects")
        try FileManager.default.createDirectory(at: projects, withIntermediateDirectories: true)
        try "#!/bin/sh\nexit 9\n".write(to: stub, atomically: true, encoding: .utf8)
        chmod(stub.path, 0o700)
        (s.copilotPath, s.claudePath, s.codexPath) = (stub.path, stub.path, stub.path)
        (s.backend, s.memoryEnabled, s.voiceMode, s.attachScreen, s.childTabsAutoFork, s.claudeWorkdir) = (.claudeCode, false, false, false, false, projects.path)
        s.memoryPath = folder.appendingPathComponent("memory").path // Never the one of whoever runs the tests.
        let log = folder.appendingPathComponent("prompts.jsonl")
        let make: @MainActor (UUID) -> ChatSession = { id in
            let backend = ScriptedBackend(log: log, tab: id)
            return ChatSession(id: id, backendOverrides: Dictionary(uniqueKeysWithValues: BackendKind.allCases.map { ($0, backend as Backend) }))
        }
        manager = SessionManager(homeSession: make(ChatSession.cantripHomeID), familiarSession: make(ChatSession.familiarID), homeBackgroundSession: make(ChatSession.cantripHomeBackgroundID))
        let manager = manager
        ActionBroker.shared.attach(manager: manager)
        ClusterRunner.shared.makeSession = make
        ClusterRunner.shared.manager = { manager }
        ClusterRunner.shared.runningProcess = { names in names.isEmpty ? nil : protectedProcess() }
        // Never Apple: what would be sent is a line in the device's folder.
        let alerts = folder.appendingPathComponent("alerts.jsonl")
        server = RemoteControlServer(manager: manager, notifications: RemoteNotifications(send: { request in
            let old = (try? Data(contentsOf: alerts)) ?? Data()
            try (old + Data("\(request.url!.lastPathComponent) ".utf8) + (request.httpBody ?? Data()) + Data("\n".utf8)).write(to: alerts, options: .atomic)
            return (Data(), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }))
        manager.onAnyRunFinished = { [weak server] in server?.notifyCompletion(for: $0) } // As HostServices does.
        server.advertisesLANService = false
        server.start(port: port, token: token, servesLAN: false)
        ServiceRunner.shared.makeEndpoint = {
            let endpoint = OpenAIEndpoint()
            DispatchQueue.main.async { MainActor.assumeIsolated { endpoint.service = OpenAIEndpointService(runner: { _ in NamedModel(device: name) }) } }
            return endpoint
        }
        ClusterSettings.ownAddress = { "http://127.0.0.1:\(port)" }
        // Also what is recorded a second after a turn ends: this process has no backend that is signed in.
        ClusterSettings.signins = { [weak self] in self?.signins ?? [:] }
        ClusterSettings.probe = { [weak self] in
            // Only the first device can sign and has simulators.
            ClusterProbe(capabilities: ["macos", "backend:claude", TabMoves.capability] + (name == "desk-a" ? ["signing", "simulator"] : []) + ServiceRunner.shared.capabilities() + [StandbyFeed.capability] + (VoterStore.binary == nil ? [] : ["voter"]), signins: self?.signins ?? [:], details: ["address": "http://127.0.0.1:\(port)", "os": "macOS", "arch": "arm64", "totalRamGB": 16, "freeRamGB": self?.freeRamGB ?? 8])
        }
    }

    /// A new tab whose folder is a repository only this device has.
    func tab(in folder: URL) throws -> ChatSession {
        let session = ClusterRunner.shared.makeSession(UUID())
        session.messages = []
        session.workdir = folder.path
        manager.attach(session, at: nil)
        return session
    }
}

private extension UserDefaults {
    @objc class func cantripSecondDevice() -> UserDefaults { ClusterSecondDevice.ownDefaults! }
}

/// The second device: started by `ClusterTwoDevicesXCTests` in a process and home of its own.
@MainActor
final class ClusterSecondDevice: XCTestCase {
    nonisolated(unsafe) fileprivate static var ownDefaults: UserDefaults?

    func testServe() async throws {
        let env = ProcessInfo.processInfo.environment
        guard let folder = env["CANTRIP_TWO_DEVICES_FOLDER"].map({ URL(fileURLWithPath: $0) }), let port = env["CANTRIP_TWO_DEVICES_PORT"].flatMap(Int.init),
              let address = env["CANTRIP_TWO_DEVICES_COORDINATOR"], env["CFFIXED_USER_HOME"] == folder.path else {
            throw XCTSkip("ClusterTwoDevicesXCTests starts this in a process of its own.")
        }
        // Preferences follow the user, not HOME, so this process would share its tabs' settings with the first one.
        let suite = try XCTUnwrap(env["CANTRIP_TWO_DEVICES_DEFAULTS"])
        Self.ownDefaults = UserDefaults(suiteName: suite)
        defer { Self.ownDefaults?.removePersistentDomain(forName: suite) }
        let standard = try XCTUnwrap(class_getClassMethod(UserDefaults.self, #selector(getter: UserDefaults.standard)))
        method_exchangeImplementations(standard, try XCTUnwrap(class_getClassMethod(UserDefaults.self, #selector(UserDefaults.cantripSecondDevice))))
        XCTAssertTrue(UserDefaults.standard === Self.ownDefaults)
        // "copies": seconds between two copies for the main device.
        TabShipper.shared.everySeconds = (try? String(contentsOf: folder.appendingPathComponent("copies"), encoding: .utf8)).flatMap(Double.init) ?? 60
        func exists(_ name: String) -> Bool { FileManager.default.fileExists(atPath: folder.appendingPathComponent(name).path) }
        // Its tabs come back through the cluster, with the scripted backend.
        CantripPaths.defaults.set([String](), forKey: "openSessionIDs")
        let name = env["CANTRIP_TWO_DEVICES_NAME"] ?? "desk-b"
        let device = try TestDevice(folder: folder, name: name, port: port, token: env["CANTRIP_KILL_LAB_TOKEN"] ?? UUID().uuidString) {
            FileManager.default.fileExists(atPath: folder.appendingPathComponent("benchmark").path) ? "example-bench" : nil
        }
        defer { device.server.stop() }
        // The driver names a step in a file: "activate" never arrives, "activate!" happens and its answer is lost.
        // "late" has this device queue a message of its own while the tab is on its way.
        ClusterLink.shared.loses = { op, done in
            let late = folder.appendingPathComponent("late")
            if op == "retire", !done, let id = (try? String(contentsOf: late, encoding: .utf8)).flatMap(UUID.init(uuidString:)) {
                try? FileManager.default.removeItem(at: late)
                _ = DispatchQueue.main.sync { MainActor.assumeIsolated { device.manager.sessions.first { $0.id == id }?.enqueue("Sent by the member", includesAmbientContext: false) } }
            }
            return (try? String(contentsOf: folder.appendingPathComponent("lose"), encoding: .utf8))?.split(separator: " ").contains { $0 == op + (done ? "!" : "") } == true
        }
        // The kill lab's owner says yes: a throwaway cluster must not put up this Mac's own prompt.
        if env["CANTRIP_KILL_LAB"] != nil { ClusterSettings.confirmOwner = { _ in true } }
        let coordinated = ClusterHost.shared.hasCluster
        ClusterSettings.start()
        let deadline = Date().addingTimeInterval(1_800)
        var state = "pending"
        // Killed while it coordinated: it asks the other device first, and is a member once that one has taken over.
        while coordinated, env["CANTRIP_KILL_LAB"] == nil || env["CANTRIP_KILL_LAB_PAIR"] == "1", ClusterSettings.member.membership == nil, Date() < deadline {
            try await Task.sleep(for: .milliseconds(20)) // check:allow-timer: it steps down within its first question
        }
        // One of the kill lab's devices coordinates from the start, or since it took over from one that was killed.
        if address == "none" || ClusterSettings.member.membership != nil || (env["CANTRIP_KILL_LAB"] != nil && coordinated) { state = "admitted" } else { // Started again: it is a member already.
            let code = try await ClusterSettings.member.requestJoin(address, name: name)
            try (code ?? "").write(to: folder.appendingPathComponent("code"), atomically: true, encoding: .utf8)
        }
        while state == "pending", Date() < deadline {
            try await Task.sleep(for: .milliseconds(100)) // check:allow-timer: asks the coordinator until the test approves
            state = try await ClusterSettings.member.pollJoin()
        }
        XCTAssertEqual(state, "admitted")
        ClusterSettings.refresh()
        device.manager.continueRestoredWork(after: 0.2, spacing: 0.1) // As the app does after a launch.
        while !exists("finish"), Date() < deadline {
            try await change(folder.appendingPathComponent("change"), device)
            if exists("writes") { try count(folder.appendingPathComponent("acknowledged")) }
            try await Task.sleep(for: .milliseconds(100)) // check:allow-timer: waits for the driver's stop file
        }
        ClusterLink.shared.stop()
        ClusterSettings.member.stop()
    }

    /// One more write each round while this device coordinates. A number is in the file only once the kernel acknowledged it.
    private func count(_ file: URL) throws {
        let host = ClusterHost.shared, now = ClusterSettings.now()
        guard host.hasCluster, host.voting.leads else { return }
        guard let (epoch, lease) = try? host.withKernel({ k in (k.coordinatorEpoch, try k.acquireLease("lab", holder: "lab", deviceId: k.coordinatorId ?? "", ttlMs: 60_000, now: now)) }), case .granted(let g) = lease else { return }
        let line = Data("\(epoch) \(g.generation) \(now)\n".utf8)
        if let out = try? FileHandle(forWritingTo: file) { try out.seekToEnd(); try out.write(contentsOf: line); try out.close() } else { try line.write(to: file) }
        _ = try? host.withKernel { try $0.releaseLease("lab", generation: g.generation) }
    }

    /// The driver has this device do to a tab what only a tampered member would: `{"id":…,"workdir":…,"settings":{…},"queue":…}`.
    private func change(_ file: URL, _ device: TestDevice) async throws {
        guard let data = try? Data(contentsOf: file), let what = try JSONSerialization.jsonObject(with: data) as? [String: Any] else { return }
        @MainActor func tab() throws -> ChatSession { try XCTUnwrap(device.manager.sessions.first { $0.id.uuidString == what["id"] as? String }) }
        // What `cantrip cluster promote` does after the owner confirmed it.
        if what["promote"] != nil {
            let copy = ClusterSettings.member.copy, now = ClusterSettings.now()
            var p = try copy.promotion(signerId: ClusterSettings.member.membership?.deviceId ?? "", now: now)
            p.signature = try ClusterHost.shared.sign(ClusterText.promotion(p))
            try copy.promote(p, now: now)
            ClusterSettings.member.reload()
            ClusterSettings.refresh()
            return try FileManager.default.removeItem(at: file)
        }
        if let code = what["approve"] as? String {
            guard let action = TestCluster.fields(SettingsManifest.manifest(local: true)).keys.first(where: { $0.hasPrefix("cluster.approve.") }) else { return } // Asked again.
            _ = try await SettingsManifest.handle(["action": action, "approval": ["code": code]], local: true)
            return try FileManager.default.removeItem(at: file)
        }
        // `cantrip cluster standby <device>`, once its probe said that it can and where it is.
        if let id = what["standby"] as? String {
            let host = ClusterHost.shared
            guard host.withKernel({ k in k.device(id).map { $0.capabilities.contains(StandbyFeed.capability) && Succession.address($0) != nil } == true }) == true else { return }
            await ClusterSettings.probeSelf()
            let key = try host.deviceKey()
            _ = try host.withKernel { k in try ClusterCLI.standby(k, id, now: ClusterSettings.now()) { (k.device(k.coordinatorId ?? "")!, key) } }
            ClusterSettings.refresh()
            return try FileManager.default.removeItem(at: file)
        }
        if let ids = what["voters"] as? [String] {
            let host = ClusterHost.shared
            // Their probes say that they can, and where they are.
            guard host.withKernel({ k in ids.allSatisfy { id in k.device(id).map { $0.capabilities.contains("voter") && ($0.tier == .witness || Succession.address($0) != nil) } == true } }) == true else { return }
            await ClusterSettings.probeSelf()
            try host.withKernel { k in try ClusterCLI.setVoters(k, try ClusterCLI.wantedVoters(k, ["add"] + ids), me: k.coordinatorId ?? "", sign: host.sign) }
            ClusterSettings.refresh()
            return try FileManager.default.removeItem(at: file)
        }
        // An agent session here calls a tool as every backend does: through this device's own relay, with the
        // server list this device keeps. What came back is in "called.json".
        if let calls = what["calls"] as? [[String: Any]], let answer = what["answer"] as? String {
            let id = (what["id"] as? String).flatMap(UUID.init(uuidString:)) ?? UUID()
            var environment = MCPRelay.Environment(server: { name in MCPRegistry.load()?.servers.first { $0.name == name } })
            environment.secrets = .memory() // Nobody is signed in to anything here.
            let relay = MCPRelay(environment: environment, path: "/tmp/cantrip-member-\(UUID().uuidString.prefix(8)).sock")
            relay.start()
            defer { relay.stop() }
            var out: [[String: Any]] = []
            if let reason = what["pin"] as? String { TabPin.pin(id, reason) }
            for call in calls {
                if let raw = call["raw"] as? [String: Any] { // What a tampered member could send.
                    let reply = try await ClusterLink.shared.post("relay/tool", raw)
                    out.append(["status": reply.status, "reply": reply.json])
                    continue
                }
                let client = MCPRelayClient(server: call["server"] as? String ?? "", tab: id, backend: call["backend"] as? String ?? "Claude Code", path: relay.path)
                do {
                    try await client.open(timeout: 60)
                    out.append(["result": try await client.request(call["method"] as? String ?? "tools/call", call["params"] as? [String: Any] ?? [:], timeout: 60)])
                } catch { out.append(["error": error.localizedDescription]) }
                client.close()
            }
            let servers = MCPRegistry.load()?.servers ?? []
            let list = try JSONSerialization.jsonObject(with: JSONEncoder().encode(servers))
            try FileManager.default.removeItem(at: file)
            return try JSONSerialization.data(withJSONObject: ["answers": out, "servers": list]).write(to: file.deletingLastPathComponent().appendingPathComponent(answer), options: .atomic)
        }
        let session = try tab(), key = "sessionTab-\(session.id.uuidString)"
        if let seconds = what["copies"] as? Double { TabShipper.shared.everySeconds = seconds }
        if let folder = what["workdir"] as? String { session.workdir = folder }
        if let settings = what["settings"] as? [String: Any] { UserDefaults.standard.set((UserDefaults.standard.dictionary(forKey: key) ?? [:]).merging(settings) { $1 }, forKey: key) }
        if let text = what["send"] as? String { session.submit(text) }
        if let on = what["private"] as? Bool { session.isPrivate = on }
        if let seconds = what["sleep"] as? Double {
            let slept = file.deletingLastPathComponent().appendingPathComponent("slept")
            Task { try? "\(await ClusterLink.shared.handOver(seconds: seconds))".write(to: slept, atomically: true, encoding: .utf8) }
        }
        if what["continue"] != nil { session.resumeInterrupted() }
        if let reason = what["pin"] as? String { TabPin.pin(session.id, reason) }
        if let title = what["card"] as? String {
            _ = try ActionBroker.shared.propose(ActionBrokerProposal(kind: .reminderCreate, title: nil, payload: ActionBrokerPayload(title: title), expiresInMinutes: nil), attachTo: session)
            device.server.scheduleMVCCPublish()
        }
        if let title = what["question"] as? String {
            session.isStreaming = true
            session.receiveInput(BackendInputRequest(kind: .question, source: "fixture", title: title, detail: "", choices: ["Red", "Blue"], allowsFreeform: false) { _ in })
            device.server.scheduleMVCCPublish()
        }
        if let text = what["queue"] as? String {
            session.childMergeHold = true
            session.enqueue(text, includesAmbientContext: false)
            session.queuePaused = true
            session.childMergeHold = false
        }
        try FileManager.default.removeItem(at: file)
    }
}
