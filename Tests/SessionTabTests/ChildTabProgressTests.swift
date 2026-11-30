import Foundation

/// A backend whose running turn can take messages from Cantrip (records them in `injected`).
private final class ProgressFixtureBackend: Backend {
    var prompts: [String] = []
    var injected: [String] = []
    var sink: ((BackendEvent) -> Void)?

    var supportsMidTurnInjection: Bool { sink != nil }
    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func injectMidTurn(_ text: String) -> Bool {
        guard sink != nil else { return false }
        injected.append(text)
        return true
    }
    func cancel() {}
    func reset() {}

    func finish(_ text: String) {
        let sink = self.sink
        self.sink = nil
        sink?(.textDelta(text))
        sink?(.done)
    }
}

extension SessionTabTests {
    /// A parent tab knows what its running child tabs are doing without asking: each child's
    /// digest (current step, latest note, changes and commits against where it started) comes with
    /// the parent's messages, a busy parent's turn hears a child's new commits (not every step,
    /// and not more often than every few minutes), and both tabs are warned once per file both
    /// changed. Reading a child never writes to its checkout.
    @MainActor
    static func testChildTabProgress() async throws {
        testChildTabDigestLine()

        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork)
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.childTabsAutoFork = false
        let savedInterval = ChildTabCoordinator.progressNoteInterval
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = saved
            ChildTabCoordinator.progressNoteInterval = savedInterval
        }
        let files = FileManager.default
        let repoURL = files.homeDirectoryForCurrentUser.appendingPathComponent("Coding/child-progress-demo", isDirectory: true)
        let scratch = files.temporaryDirectory.appendingPathComponent("cantrip-child-progress-\(UUID().uuidString)", isDirectory: true)
        try? files.removeItem(at: repoURL)
        try files.createDirectory(at: repoURL, withIntermediateDirectories: true)
        try files.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer {
            try? files.removeItem(at: repoURL)
            try? files.removeItem(at: scratch)
            ChildTabRepositories.invalidate()
        }
        let repo = repoURL.path
        @discardableResult
        func git(_ arguments: String..., in directory: String? = nil) -> String {
            let result = ChildTabGit.run(directory ?? repo, arguments, timeout: 30)
            precondition(result?.succeeded == true, "git \(arguments.joined(separator: " ")): \(result?.error ?? "timed out")")
            return result?.output ?? ""
        }
        func write(_ text: String, _ path: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }
        git("init", "-q", "-b", "main")
        git("config", "user.name", "Progress Test")
        git("config", "user.email", "progress@example.com")
        try write("one\ntwo\n", repo + "/a.txt")
        try write("alpha\n", repo + "/b.txt")
        git("add", "-A")
        git("commit", "-q", "-m", "Start")

        let store = ChildTabStore.shared
        let manager = SessionManager()
        let coordinator: ChildTabCoordinator = manager.childTabs
        var backends: [UUID: ProgressFixtureBackend] = [:]
        coordinator.makeSession = { id in
            let backend = ProgressFixtureBackend()
            backends[id] = backend
            return ChatSession(id: id, copilotBackend: backend)
        }
        coordinator.worktreesRoot = scratch.appendingPathComponent("worktrees", isDirectory: true)
        let parentBackend = ProgressFixtureBackend()
        let parent = ChatSession(copilotBackend: parentBackend)
        parent.workdir = repo
        try parent.updateTab(name: "Engine")
        manager.sessions = [parent]
        manager.select(parent.id)
        defer { for session in manager.sessions { session.cancel() } }

        parent.submitRemote("Rework the engine", mode: .queue)
        try await waitForJournalTest { parentBackend.prompts.count == 1 }
        parent.submitRemote("Write the parser", mode: .queue)
        let item = try requireProgress(parent.queued.last)
        let child = try await coordinator.fork(parentID: parent.id, itemID: item.id)
        let childBackend = try requireProgress(backends[child.id])
        try await waitForJournalTest { childBackend.prompts.count == 1 }
        let record = try requireProgress(store.record(child.id))
        let tree = try requireProgress(record.worktree)
        func indexStamp() -> Date? {
            let path = git("rev-parse", "--path-format=absolute", "--git-path", "index", in: tree)
            return (try? files.attributesOfItem(atPath: path))?[.modificationDate] as? Date
        }

        // 1. The child commits, edits and adds files, and says what it's doing. The busy parent's
        // turn hears its digest: the step it's on, its latest note, its changes and commits.
        childBackend.sink?(.textDelta("I'm reading the header list now."))
        childBackend.sink?(.activity(ToolActivity(
            id: "edit-1", title: "Edit Parser.swift", toolName: "edit", state: .running, input: nil, output: nil,
            fileChanges: [ToolFileChange(id: "c1", path: tree + "/Parser.swift", diff: "+parse")], terminalCommand: nil)))
        try await waitForJournalTest { child.currentActivity != nil }
        try write("func parse() {}\n", tree + "/Parser.swift")
        git("add", "Parser.swift", in: tree)
        git("commit", "-q", "-m", "Add the parser", in: tree)
        try write("one\ntwo\nthree\n", tree + "/a.txt")
        try write("draft\n", tree + "/notes.md")
        let stamp = indexStamp()
        await coordinator.refreshProgress()
        precondition(indexStamp() == stamp, "reading the child's checkout doesn't rewrite its index")
        try await waitForJournalTest { parentBackend.injected.count == 1 }
        var note = parentBackend.injected[0]
        precondition(note.hasPrefix("(Cantrip: progress of your running child tab")
                     && note.contains("“Write the parser” (\(child.id.uuidString)): working · now: Edit Parser.swift")
                     && note.contains("latest note: “I'm reading the header list now.”")
                     && note.contains("changed vs main: 3 files +2 −0: Parser.swift +1 −0, a.txt +1 −0, notes.md (new)")
                     && note.contains("1 commit: ") && note.contains(" Add the parser") && note.count < 1_000, note)
        precondition(childBackend.injected.isEmpty, "no overlap yet, so the child hears nothing")

        // No new commit: nothing more. A second commit within the quiet interval waits; after it, it's told.
        await coordinator.refreshProgress()
        try write("func parse() { /* v2 */ }\n", tree + "/Parser.swift")
        git("commit", "-q", "-am", "Handle comments", in: tree)
        await coordinator.refreshProgress()
        try await Task.sleep(nanoseconds: 100_000_000)
        precondition(parentBackend.injected.count == 1, "not on every refresh, and not more often than every few minutes")
        ChildTabCoordinator.progressNoteInterval = 0
        await coordinator.refreshProgress()
        try await waitForJournalTest { parentBackend.injected.count == 2 }
        precondition(parentBackend.injected[1].contains("2 commits: ") && parentBackend.injected[1].contains(" Handle comments"),
                     parentBackend.injected[1])

        // 2. Parent and child change the same file: each is warned once, naming it.
        try write("ONE\ntwo\n", repo + "/a.txt")
        await coordinator.refreshProgress()
        try await waitForJournalTest { parentBackend.injected.count == 3 && childBackend.injected.count == 1 }
        note = parentBackend.injected[2]
        precondition(note.hasPrefix("(Cantrip: your running child tab “Write the parser” (ID \(child.id.uuidString)) is changing files")
                     && note.contains(": a.txt.") && note.contains("tab ask \(child.id.uuidString)"), note)
        note = childBackend.injected[0]
        precondition(note.hasPrefix("(Cantrip: your parent tab “Engine” has also changed a.txt since you started")
                     && note.contains("tab ask \(parent.id.uuidString)"), note)
        await coordinator.refreshProgress()
        try await Task.sleep(nanoseconds: 100_000_000)
        precondition(parentBackend.injected.count == 3 && childBackend.injected.count == 1, "warned once per file")
        precondition(coordinator.progress[child.id]?.overlaps == ["a.txt"])

        // 3. The parent's next message carries the digest (with the overlap) and when to check it.
        parent.submitRemote("Next engine step", mode: .queue)
        parentBackend.finish("Engine reworked.")
        try await waitForJournalTest { parentBackend.prompts.count == 2 }
        let prompt = parentBackend.prompts[1]
        precondition(prompt.contains("Before you start work that may overlap a running child")
                     && prompt.contains("Now:\n- “Write the parser” (\(child.id.uuidString)): working · now: Edit Parser.swift")
                     && prompt.contains("2 commits: ") && prompt.contains("ALSO CHANGED IN YOUR CHECKOUT SINCE IT STARTED: a.txt")
                     && prompt.contains("Next engine step"), prompt)
        precondition(git("status", "--porcelain", in: tree).contains("notes.md"), "the child's work is as it left it")

        // 4. A finished child's progress is dropped (its merge note takes over).
        await coordinator.refreshProgress()
        let told = parentBackend.injected.count
        childBackend.finish("Summary: Wrote the parser.")
        try await waitForJournalTest { store.record(child.id)?.state.isRunning == false }
        precondition(coordinator.progress[child.id] == nil && parentBackend.injected.count == told, "a finished child's progress is dropped")
        parentBackend.finish("Done.")
        print("Child tab progress digests, commit notes and overlap warnings passed")
    }

    /// The digest line: what it says and how long it can get.
    static func testChildTabDigestLine() {
        let id = UUID(uuidString: "11111111-2222-3333-4444-555555555555")!
        var record = ChildTab(id: id, parentID: UUID(), queueItemID: UUID(), title: "Build the emulator",
                              prompt: "Build it", parentTitle: "Engine", createdAt: Date(), updatedAt: Date())
        record.baseBranch = "main"
        var progress = ChildTabProgress(head: "abc")
        progress.files = (1...30).map { .init(path: "tools/emulator/file\($0).swift", added: $0, removed: 1) }
        progress.untracked = ["tools/emulator/new.swift", "notes.md"]
        progress.commits = (1...20).map { "abc12\($0 % 10) Step \($0) of the emulator" }
        progress.commitCount = 25
        progress.overlaps = ["a.swift", "b.swift", "c.swift", "d.swift", "e.swift", "f.swift", "g.swift"]
        let line = record.liveStatusLine(activity: "Run make test", progress: progress,
                                         lastNote: "## " + String(repeating: "Checking the decoder table. ", count: 20)) ?? ""
        precondition(line.hasPrefix("- “Build the emulator” (\(id.uuidString)): working · now: Run make test · latest note: “## Checking")
                     && line.contains("changed vs main: 32 files +465 −30: tools/emulator/file1.swift +1 −1")
                     && line.contains("(+26 more)") && line.contains("25 commits, latest: ")
                     && line.contains("Step 20 of the emulator"), line)
        precondition(line.count <= ChildTab.liveLineLimit, "capped: \(line.count)")
        // Everything at once, with long names: still capped, ending with an ellipsis.
        progress.overlaps = (1...12).map { "very/long/path/name/for/a/source/file/number/\($0)/in/the/emulator/tree.swift" }
        let full = record.liveStatusLine(activity: String(repeating: "x", count: 300), progress: progress) ?? ""
        precondition(full.count == ChildTab.liveLineLimit && full.hasSuffix("…"), "\(full.count)")
        // Without a read of its checkout yet, the files its tools edited stand in.
        let early = record.liveStatusLine(activity: "Edit a.swift", touched: ["a.swift"]) ?? ""
        precondition(early.hasSuffix("files so far: a.swift") && !early.contains("commit"), early)
    }

    private static func requireProgress<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }
}
