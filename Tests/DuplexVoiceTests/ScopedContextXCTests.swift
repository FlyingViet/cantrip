import Foundation
import XCTest
@testable import Cantrip

final class ScopedContextXCTests: XCTestCase {
    private let fm = FileManager.default
    private let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
    private let tab = UUID()
    private let other = UUID()
    private let lesson = "Compare empty input with a populated queue."
    private func path(_ name: String) -> URL { root.appendingPathComponent(name) }
    private var config: ScopedContext {
        .init(projects: [
            .init(name: "Iris", root: path("Iris").path, domain: "mobile", aliases: ["the port"],
                  components: ["Sources", "Sources/Search"]),
            .init(name: "Elm", root: path("Elm").path, domain: "mobile"),
            .init(name: "Cedar", root: path("Cedar").path, domain: "mobile"),
            .init(name: "Pine", root: path("Pine").path)
        ], layers: [
            "global": .init(preferences: "Confirm before publishing."),
            "domain:coding": .init(preferences: "Run regression checks."),
            "domain:personal": .init(notes: ["personal.md"]),
            "group:mobile": .init(notes: ["devices.md"], reusable: ["queue": lesson]),
            "project:Iris": .init(notes: ["iris.md", "escape.md", "../outside.md"], skills: ["index", "off"]),
            "project:Iris/Sources": .init(preferences: "Keep tests deterministic."),
            "project:Iris/Sources/Search": .init(notes: ["search.md"], skills: ["local"]),
            "project:Elm": .init(notes: ["elm.md"]),
            "agent:\(tab)": .init(notes: ["owned.md"]),
            "task:\(other)": .init(notes: ["task.md"])
        ])
    }
    override func setUpWithError() throws {
        if !SecretRedaction.isLoaded {
            SecretRedaction.update([])
            addTeardownBlock { SecretRedaction.resetLoadedForTesting() }
        }
        for folder in ["Iris/.git", "Iris/Sources/Search", "Elm/.git", "Pine/.git", "Cedar/.git", "vault"] {
            try fm.createDirectory(at: path(folder), withIntermediateDirectories: true)
        }
    }
    override func tearDownWithError() throws { try fm.removeItem(at: root) }

    private func project(_ name: String, child: Bool = false) -> ScopedContext.Role {
        .project(tab, directory: path(name).path, child: child)
    }

    func testAuthorizationBeforeIOAndLayerOrder() throws {
        var catalog = config
        catalog.tabProjects = [other.uuidString: ["Iris", "Elm"]]
        let cases: [(ScopedContext.Role, [String])] = [
            (project("Iris"), ["devices.md", "iris.md", "escape.md"]),
            (project("Iris/Sources/Search"), ["devices.md", "iris.md", "escape.md", "search.md"]),
            (.project(other, directory: root.path, child: false), ["devices.md", "iris.md", "escape.md", "elm.md"]),
            (project("Iris-other"), []),
            (.home, []), (.familiar, ["personal.md"]),
            (.specialist(tab, coding: false), ["personal.md", "owned.md"]),
            (.specialist(other, coding: true), []),
            (.task(other, owner: tab, coding: false), ["personal.md", "owned.md", "task.md"]),
            (.task(tab, owner: nil, coding: false), [])
        ]
        for (role, names) in cases {
            var opened = [String]()
            let grant = catalog.grant(for: role)
            let selection = catalog.select(grant, query: "devices iris escape search elm personal owned task outside",
                                          previous: nil, backend: .copilot, library: SkillsLibrary(home: root),
                                          knowledge: .init(vault: root.path, root: root)) {
                opened.append($0)
                return "DATA:\($0)"
            }
            XCTAssertEqual(opened, names.sorted(), "\(role)")
            XCTAssertTrue(selection.stable.hasPrefix("Confirm before publishing."))
            XCTAssertEqual(selection.stable.contains("Keep tests deterministic."), names.contains("search.md"))
            if names.contains("elm.md") { XCTAssertEqual(grant.learningKey, "tab:\(other)") }
        }
        XCTAssertEqual(catalog.grant(for: project("Iris/Sources/Search")).keys,
                       ["global", "domain:coding", "group:mobile", "project:Iris", "project:Iris/Sources", "project:Iris/Sources/Search"])
        let unknown = catalog.grant(for: project("Iris-other"))
        let moved = catalog.grant(for: project("unbound"))
        let key = try XCTUnwrap(unknown.learningKey)
        XCTAssertNotEqual(unknown.storageKey(key, config: catalog), moved.storageKey(key, config: catalog))
    }

    func testLinkedWorktreeRequiresReciprocalRegistrationAndKeepsChildIsolated() throws {
        try fm.createDirectory(at: path("child/Sources/Search"), withIntermediateDirectories: true)
        let metadata = path("Iris/.git/worktrees/child")
        try fm.createDirectory(at: metadata, withIntermediateDirectories: true)
        let git = path("child/.git")
        try "gitdir: \(metadata.path)\n".write(to: git, atomically: true, encoding: .utf8)
        let role = project("child/Sources/Search", child: true)
        XCTAssertNil(config.grant(for: role).project)
        try "\(git.path)\n".write(to: metadata.appendingPathComponent("gitdir"), atomically: true, encoding: .utf8)
        let grant = config.grant(for: role)
        XCTAssertEqual(grant.checkout, path("child").path)
        XCTAssertEqual(grant.keys.suffix(2), ["project:Iris/Sources/Search", "child:\(tab)"])
        let history = ContextKnowledge(vault: root.path, root: root)
        try history.record(grant, config: config, reply: "Procedure [queue]: \(lesson)", skills: [],
                           witness: .init(run: UUID(), tab: tab, date: Date(), proof: [.regression]), acceptance: .verified)
        XCTAssertEqual(history.recall(grant, config: config) { _ in true }.count, 1)
        XCTAssertEqual(history.recall(config.grant(for: project("Iris/Sources/Search")), config: config) { _ in true }, [])
    }

    func testSkillDiscoveryRespectsBackendAndExistingLinksWithoutMigration() throws {
        let library = SkillsLibrary(home: root)
        for name in ["index", "off", "local"] {
            try fm.createDirectory(at: library.skillFolder(name), withIntermediateDirectories: true)
            try "reference".write(to: library.skillFolder(name).appendingPathComponent("SKILL.md"), atomically: true, encoding: .utf8)
        }
        for folder in [path(".agents/skills"), path(".claude/skills"), path("Iris/.agents/skills")] {
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            let name = folder.path.contains("/Iris/") ? "local" : "index"
            try fm.createSymbolicLink(at: folder.appendingPathComponent(name), withDestinationURL: library.skillFolder(name))
        }
        try library.saveManifest(.init(skills: [
            "index": .init(enabled: true), "off": .init(enabled: false), "local": .init(enabled: false)
        ]))
        let before = try Data(contentsOf: library.manifestFile)
        let grant = config.grant(for: project("Iris/Sources/Search"))
        for kind in [BackendKind.copilot, .codex, .antigravity, .claudeCode, .copilotRemote, .localModel] {
            let actual = config.permittedSkills(grant, backend: kind, library: library)
            let expected = kind == .claudeCode ? ["index"] : [.copilotRemote, .localModel].contains(kind) ? [] : ["index", "local"]
            XCTAssertEqual(actual, expected)
        }
        XCTAssertEqual(config.permittedSkills(config.grant(for: .familiar), backend: .copilot, library: library), [])
        XCTAssertEqual(try Data(contentsOf: library.manifestFile), before)
        XCTAssertEqual(try fm.destinationOfSymbolicLink(atPath: path("Iris/.agents/skills/local").path), library.skillFolder("local").path)
    }

    func testNoLessonWrittenBeforeMaskingIsReady() throws {
        let store = ContextKnowledge(vault: "fixture", root: root)
        SecretRedaction.resetLoadedForTesting()
        defer { SecretRedaction.update([]) }
        XCTAssertThrowsError(try store.record(config.grant(for: project("Iris")), config: config,
            reply: "Procedure [queue]: \(lesson)", skills: [],
            witness: .init(run: UUID(), tab: tab, date: Date(), proof: [.regression]), acceptance: .verified))
        XCTAssertFalse(fm.fileExists(atPath: store.directory.path))
    }

    func testVerifiedLearningDedupExpiryAndSafePromotion() throws {
        let now = Date()
        let store = ContextKnowledge(vault: "fixture", root: root, now: now)
        let id = UUID()
        func learn(_ name: String, run: UUID, body: String, acceptance: HarnessAcceptance = .verified, offset: Double = 0) throws {
            try store.record(config.grant(for: project(name)), config: config, reply: "Procedure [queue]: \(body)",
                             skills: ["index"], witness: .init(run: run, tab: tab, date: now.addingTimeInterval(offset),
                                                              proof: [.regression]), acceptance: acceptance)
        }
        func read(_ name: String, after days: Double = 0) -> [String] {
            let fresh = ContextKnowledge(vault: "fixture", root: root, now: now.addingTimeInterval(days * 86400))
            return fresh.recall(config.grant(for: project(name)), config: config, permitted: ["index"]) { _ in true }
        }
        try learn("Iris", run: id, body: lesson, acceptance: .partiallyVerified)
        XCTAssertTrue(read("Iris").isEmpty, "\(read("Iris"))")
        try learn("Iris", run: id, body: lesson)
        try learn("Iris", run: id, body: lesson)
        XCTAssertEqual(read("Iris"), ["Past procedure [queue]: \(lesson)"])
        try learn("Iris", run: UUID(), body: lesson, offset: 1)
        XCTAssertTrue(read("Iris").contains { $0.contains("Repeated verified skill") })
        XCTAssertTrue(read("Cedar").isEmpty)
        try learn("Elm", run: UUID(), body: lesson, offset: 2)
        XCTAssertEqual(read("Cedar"), ["Corroborated procedure [queue]: \(lesson)"])
        XCTAssertTrue(read("Pine").isEmpty)
        XCTAssertTrue(store.recall(config.grant(for: .home), config: config) { _ in true }.isEmpty)
        try learn("Elm", run: UUID(), body: "Retire the old comparison.", offset: 3)
        XCTAssertFalse(read("Elm").joined().contains(lesson))
        XCTAssertTrue(read("Cedar").isEmpty)
        XCTAssertTrue(read("Iris", after: 91).isEmpty)
        XCTAssertTrue(store.recall(config.grant(for: project("Iris")), config: config) { _ in false }.isEmpty)
        XCTAssertNil(ContextKnowledge.procedure(in: "Procedure [../outside]: example"))
        XCTAssertNil(ContextKnowledge.procedure(in: "Procedure [bad]: " + "ghp_" + String(repeating: "a", count: 32)))
        try ContextKnowledge(vault: "fixture", root: root, now: now.addingTimeInterval(91 * 86400)).consolidate()
        XCTAssertTrue(read("Iris").isEmpty, "\(read("Iris"))")
    }

    func testHistoryReferencesOnlyTheAuthorizedRunAndHonorsDeletion() throws {
        let database = try StateStore(url: path("state.sqlite"), blobsDirectory: path("blobs"))
        defer { database.close() }
        let store = ContextKnowledge(vault: "fixture", root: root)
        let grant = config.grant(for: project("Iris"))
        let witness = ContextKnowledge.Witness(run: UUID(), tab: tab, date: Date(), proof: [.regression])
        var reply = ChatMessage(role: .assistant, text: "Queue marker 731")
        reply.runID = witness.run
        var unrelated = ChatMessage(role: .assistant, text: "Queue outside the authorized run")
        unrelated.runID = UUID()
        try database.saveMessages(sessionID: tab, messages: [reply, unrelated])
        try store.record(grant, config: config, reply: "Procedure [queue]: \(lesson)", skills: [],
                         witness: witness, acceptance: .verified)
        func history(_ name: String, _ query: String = "Recall queue history") -> String {
            store.history(config.grant(for: project(name)), config: config, store: database, query: query,
                          excluding: []).joined()
        }
        XCTAssertEqual(history("Iris"), "Earlier reply (not proof): Queue marker 731")
        XCTAssertEqual(history("Iris", "Build queue"), "")
        XCTAssertEqual(history("Elm"), "")
        database.revokeSession(tab)
        XCTAssertEqual(history("Iris"), "")
        database.unrevokeSession(tab)
        try database.deleteMessages(sessionID: tab, ids: [reply.id])
        XCTAssertEqual(history("Iris"), "")
        try store.consolidate(removing: [witness.run])
        XCTAssertTrue(store.recall(grant, config: config) { _ in true }.isEmpty)
    }

    func testOnlySuccessfulPermittedSkillActivitiesCount() {
        func event(_ name: String, _ succeeded: Bool) -> ToolActivity {
            let activity = ToolActivityFactory.start(id: name, toolName: "skill", arguments: ["skill": name])
            return ToolActivityFactory.complete(activity, id: name, success: succeeded, output: "done")
        }
        let result = ContextKnowledge.usedSkills(in: [event("index", true), event("forbidden", true),
                                                       event("broken", false)], permitted: ["index", "broken"])
        XCTAssertEqual(result, ["index"])
    }

    func testBindingsAndLedgerRejectLinksAndPermissiveFiles() throws {
        let file = path("bindings/owner.json")
        try ContextFile.write(config, to: file)
        XCTAssertEqual(try ScopedContext.load(from: file), config)
        let link = path("bindings/link.json")
        try fm.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try ScopedContext.load(from: link))
        try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
        XCTAssertThrowsError(try ScopedContext.load(from: file))
        try fm.setAttributes([.posixPermissions: 0o600], ofItemAtPath: file.path)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path("bindings").path)
        XCTAssertThrowsError(try ScopedContext.load(from: file))
        let knowledge = ContextKnowledge(vault: "fixture", root: root)
        try fm.createSymbolicLink(at: knowledge.directory, withDestinationURL: path("bindings"))
        XCTAssertThrowsError(try knowledge.correct(alias: "the port", owner: tab))
    }

    func testDirectoryRetainsConstraintsAndFullPrivacyProjection() {
        let data = HomeTurnContext.Catalog(taskModels: "", tasks: "", mentioned: "",
            tabs: "Open tabs:\n- 1: unrelated marker\n- 2: do not release without approval",
            handoffs: "Done when: ticket confirmed", background: "", agents: "original specialist data",
            rules: "Approval required", views: "", spaces: "", suggestions: "", schemas: "")
        let context = HomeTurnContext(catalog: data, focus: nil, owners: [], matchedTasks: [], tasksFile: "tasks",
                                      directory: "Directory marker")
        XCTAssertFalse(context.text.contains("unrelated marker"))
        for item in ["do not release without approval", "ticket confirmed", "Approval required", "Directory marker"] {
            XCTAssertTrue(context.text.contains(item))
        }
        let gate = context.privacyInput("query" + context.text + "\nretrieved")
        for item in ["original specialist data", "unrelated marker", "Directory marker", "retrieved"] {
            XCTAssertTrue(gate.contains(item))
        }
    }

    func testRoutingCorrectionsAmbiguityOverridesAndEvidence() throws {
        let specialist = UUID()
        var directory = ContextDirectory(entries: [
            .init(id: tab, name: "Iris", role: "project", responsibility: "Native app", aliases: ["the port"]),
            .init(id: other, name: "Elm", role: "project", responsibility: "API"),
            .init(id: specialist, name: "Check", role: "coding", responsibility: "Rendering performance review")
        ])
        XCTAssertEqual(directory.owner(query: "Update the port"), tab)
        XCTAssertEqual(directory.owner(query: "Any updates?", previousUser: "Iris status"), tab)
        XCTAssertNil(directory.owner(query: "Any updates?", previousUser: "Compare Elm and Iris"))
        XCTAssertNil(directory.owner(query: "Compare Elm and the port"))
        XCTAssertNil(directory.owner(query: "the portal"))
        XCTAssertNil(directory.owner(query: "do that again"))
        XCTAssertEqual(directory.owner(query: "@Elm please review Iris"), other)
        XCTAssertEqual(directory.owner(query: "send to \(tab) about Elm"), tab)
        let correction = try XCTUnwrap(directory.correction("When I say \"the port\", I mean Elm."))
        XCTAssertNil(directory.correction("When I say \"new access\", I mean Elm."))
        let knowledge = ContextKnowledge(vault: "fixture", root: root)
        try knowledge.correct(alias: correction.alias, owner: correction.owner)
        XCTAssertEqual(knowledge.routing().corrections?["the port"], other)
        directory.corrections = ["the port": "Elm"]
        XCTAssertEqual(directory.owner(query: "Update the port"), other)
        let request = "Improve rendering performance"
        let kind = try XCTUnwrap(ContextDirectory.kind(request))
        for index in 0...2 {
            try knowledge.recordRoute(kind, witness: .init(run: UUID(), tab: specialist, date: Date(), proof: [.performance]),
                                      acceptance: index == 0 ? .unverified : .verified)
            directory.scores = knowledge.routing().routes.mapValues(\.count)
            XCTAssertEqual(directory.owner(query: request), index == 2 ? specialist : nil)
        }
        XCTAssertEqual(directory.owner(query: "Improve rendering performance for Elm"), other)
    }

    @MainActor
    func testFirstSendOnlyAndFlagRollback() throws {
        let defaults = CantripPaths.defaults
        let key = ScopedContext.preference
        let old = defaults.object(forKey: key)
        let file = ScopedContext.file
        XCTAssertNotNil(CantripPaths.xctestHomeDirectory)
        guard CantripPaths.xctestHomeDirectory != nil, !fm.fileExists(atPath: file.path) else { return XCTFail("Expected isolated home") }
        try PrivateFile.write(config, to: file)
        defer { defaults.set(old, forKey: key); try? fm.removeItem(at: file) }
        let session = ChatSession()
        let original = session.workdir
        defer { UserDefaults.standard.removeObject(forKey: TabDefaults.workdir(session.id)) }
        try session.updateTab(name: "Iris")
        defaults.set(false, forKey: key)
        session.selectInitialProject(for: "Build Iris")
        XCTAssertEqual(session.workdir, original)
        defaults.set(true, forKey: key)
        session.selectInitialProject(for: "Build Iris and Elm")
        XCTAssertEqual(session.workdir, original)
        session.messages = [ChatMessage(role: .user, text: "Active")]
        session.selectInitialProject(for: "Build Iris")
        XCTAssertEqual(session.workdir, original)
        session.messages = []
        session.selectInitialProject(for: "Build Iris")
        XCTAssertEqual(session.workdir, path("Iris").path)
        XCTAssertFalse(session.allowsPersonalAmbient)
        let settings = AppSettings.shared
        let oldMemory = settings.memoryEnabled
        defer { settings.memoryEnabled = oldMemory }
        settings.memoryEnabled = true
        let run = UUID()
        session.currentRunID = run
        let grant = config.grant(for: try XCTUnwrap(session.scopedRole))
        session.scopedTurn = .init(run: run, config: config, grant: grant, vault: settings.memoryPath,
                                   backend: .copilot, permittedSkills: [])
        XCTAssertTrue(session.scopedDispatchAllowed())
        var revoked = config
        revoked.layers["project:Iris"] = nil
        try ContextFile.write(revoked, to: file)
        XCTAssertFalse(session.scopedDispatchAllowed())
        try ContextFile.write(config, to: file)
        session.workdir = path("Elm").path
        XCTAssertFalse(session.scopedDispatchAllowed())
        session.currentRunID = nil
        session.workdir = NSHomeDirectory()
        session.selectInitialProject(for: "Build Iris")
        XCTAssertEqual(session.workdir, NSHomeDirectory())
        defaults.set(false, forKey: key)
        XCTAssertNil(ScopedContext.current())
        XCTAssertTrue(session.allowsPersonalAmbient)
        XCTAssertEqual(try ScopedContext.load(from: file), config)
    }

    @MainActor
    func testSessionPreparationPersistsOnlyProvenLessonsAcrossTabs() async throws {
        guard CantripPaths.xctestHomeDirectory != nil, !fm.fileExists(atPath: ScopedContext.file.path) else {
            return XCTFail("Expected isolated host configuration")
        }
        let settings = AppSettings.shared
        let defaults = CantripPaths.defaults
        let prior = (settings.memoryPath, settings.memoryEnabled, defaults.object(forKey: ScopedContext.preference))
        let first = ChatSession(), second = ChatSession()
        defer {
            for session in [first, second] {
                session.isStreaming = false
                session.currentRunID = nil
                UserDefaults.standard.removeObject(forKey: TabDefaults.workdir(session.id))
            }
            settings.memoryPath = prior.0
            settings.memoryEnabled = prior.1
            defaults.set(prior.2, forKey: ScopedContext.preference)
            try? fm.removeItem(at: ScopedContext.file)
        }
        settings.memoryEnabled = true
        settings.memoryPath = path("vault").path
        try ContextFile.write(config, to: ScopedContext.file)
        defaults.set(true, forKey: ScopedContext.preference)
        try "Personal sentinel".write(to: path("vault/personal.md"), atomically: true, encoding: .utf8)
        func prepare(_ session: ChatSession, folder: String) async -> String {
            session.workdir = path(folder).path
            session.isStreaming = true
            session.currentRunID = UUID()
            let ready = expectation(description: "scoped preparation")
            var output = ""
            session.prepareMemory(onto: "Goal: check queue", query: "queue personal", backendKind: .copilot,
                                  generation: session.streamGeneration) {
                output = $0
                ready.fulfill()
            }
            await fulfillment(of: [ready], timeout: 5)
            return output
        }
        let original = await prepare(first, folder: "Iris")
        XCTAssertTrue(original.contains("Goal: check queue"))
        XCTAssertFalse(original.contains("Personal sentinel"))
        let run = try XCTUnwrap(first.currentRunID)
        first.promptRoute = .init(backend: .copilot, model: "fixture")
        var reply = ChatMessage(role: .assistant, text: "Procedure [queue]: \(lesson)")
        reply.runID = run
        first.messages = [reply]
        var profile = HarnessTurnProfile()
        profile.observed = [.behavior, .boundary]
        first.learnScopedProcedure(run: run, snapshot: (profile, .verified), now: Date())
        ContextKnowledge.writes.sync {}
        let fresh = await prepare(second, folder: "Iris")
        XCTAssertTrue(fresh.contains(lesson))
        let sibling = await prepare(second, folder: "Elm")
        XCTAssertFalse(sibling.contains(lesson))
        XCTAssertFalse(sibling.contains("Personal sentinel"))
    }

    @MainActor
    func testBackendAssemblyAndSymlinkRejection() async throws {
        try "Recall marker B7".write(to: path("vault/search.md"), atomically: true, encoding: .utf8)
        try "outside sentinel".write(to: path("outside.md"), atomically: true, encoding: .utf8)
        try fm.createSymbolicLink(at: path("vault/escape.md"), withDestinationURL: path("outside.md"))
        let tab = ChatSession()
        let query = "Review search and escape. Do not deploy. Done when: verify B7."
        for kind in [BackendKind.claudeCode, .copilot, .codex, .antigravity] {
            let result = await MemoryStore.scopedBlock(config: config, grant: config.grant(for: project("Iris/Sources/Search")),
                query: query, previous: nil, path: path("vault").path, backend: kind, library: .init(home: root))
            let prompt = query + result.stable + result.retrieved
            let input = BackendRequest(prompt: prompt, userMessage: query, previousTurns: [])
            let output = tab.preparedDispatch(input, route: .init(backend: kind, model: "fixture"), materials: .init())
            XCTAssertEqual(output.userMessage, query)
            for text in [query, "Confirm before publishing.", "Keep tests deterministic.", "Recall marker B7"] {
                XCTAssertTrue(output.prompt.contains(text))
            }
            XCTAssertFalse(output.prompt.contains("outside sentinel"))
            let privacy = PrivacyRules.split(message: prompt)
            XCTAssertTrue(privacy.retrieved.contains("Recall marker B7"))
            XCTAssertTrue(privacy.withoutMemory.contains(query))
            let combined = PrivacyRules.split(message: prompt + "\n\n" + HomeFTS5Retrieval.suffixHeader + "{}\n" + HomeFTS5Retrieval.suffixFooter)
            XCTAssertTrue(combined.retrieved.contains("Recall marker B7"))
            XCTAssertTrue(combined.retrieved.contains("</cantrip-fts5-data>"))
            XCTAssertEqual(ConversationContextBuilder.stripInjectedEnvelopes(prompt), query)
        }
    }
}
