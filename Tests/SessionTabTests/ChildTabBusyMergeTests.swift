import Foundation

/// A parent's backend that can take messages into its running turn (or not, `injects`).
private final class BusyMergeParentBackend: Backend {
    var prompts: [String] = []
    var injected: [String] = []
    var injects = true
    var sink: ((BackendEvent) -> Void)?

    var supportsMidTurnInjection: Bool { injects && sink != nil }
    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
    }
    func injectMidTurn(_ text: String) -> Bool {
        guard injects, sink != nil else { return false }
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

private final class BusyMergeChildBackend: Backend {
    var prompts: [String] = []
    var sink: ((BackendEvent) -> Void)?

    func send(_ request: BackendRequest, workdir: String, onEvent: @escaping (BackendEvent) -> Void) {
        prompts.append(request.prompt)
        sink = onEvent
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
    /// A finished child merges into its parent's checkout while the parent works, when the merge is
    /// clean and touches none of the parent's uncommitted files, and the parent's running turn is
    /// told. Otherwise it waits with the reason and nothing in the checkout changes: an overlap with
    /// the parent's edits (merged once the parent commits), a conflict (left to the idle-time
    /// choices), staged changes, a running git command. A tab can keep the old merge-when-idle
    /// behavior, and a parent whose turn can't take a message hears about the merge next time.
    @MainActor
    static func testChildTabBusyMerge() async throws {
        let settings = AppSettings.shared
        let saved = (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork)
        settings.backend = .copilot
        settings.memoryEnabled = false
        settings.voiceMode = false
        settings.childTabsAutoFork = false
        let savedRetry = ChildTabCoordinator.busyRetryInterval
        ChildTabCoordinator.busyRetryInterval = 200_000_000
        defer {
            (settings.backend, settings.memoryEnabled, settings.voiceMode, settings.childTabsAutoFork) = saved
            ChildTabCoordinator.busyRetryInterval = savedRetry
        }
        let files = FileManager.default
        let repoURL = files.homeDirectoryForCurrentUser.appendingPathComponent("Coding/child-busy-demo", isDirectory: true)
        let scratch = files.temporaryDirectory.appendingPathComponent("cantrip-busy-merge-\(UUID().uuidString)", isDirectory: true)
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
        /// `git status --porcelain` as printed (`ChildTabGit.run` trims, which would cut the first column).
        func status() -> String {
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/git")
            process.arguments = ["-C", repo, "status", "--porcelain"]
            let pipe = Pipe()
            process.standardOutput = pipe
            try? process.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            process.waitUntilExit()
            return String(decoding: data, as: UTF8.self)
        }
        func write(_ text: String, _ path: String) throws { try text.write(toFile: path, atomically: true, encoding: .utf8) }
        func read(_ path: String) -> String { (try? String(contentsOfFile: path, encoding: .utf8)) ?? "" }
        git("init", "-q", "-b", "main")
        git("config", "user.name", "Busy Merge Test")
        git("config", "user.email", "busy-merge@example.com")
        try write("one\ntwo\nthree\nfour\nfive\n", repo + "/a.txt")
        try write("alpha\nbeta\n", repo + "/b.txt")
        try write("x\n", repo + "/c.txt")
        git("add", "-A")
        git("commit", "-q", "-m", "Start")

        let store = ChildTabStore.shared
        let manager = SessionManager()
        let coordinator: ChildTabCoordinator = manager.childTabs
        var backends: [UUID: BusyMergeChildBackend] = [:]
        coordinator.makeSession = { id in
            let backend = BusyMergeChildBackend()
            backends[id] = backend
            return ChatSession(id: id, copilotBackend: backend)
        }
        coordinator.worktreesRoot = scratch.appendingPathComponent("worktrees", isDirectory: true)
        let parentBackend = BusyMergeParentBackend()
        let parent = ChatSession(copilotBackend: parentBackend)
        parent.workdir = repo
        try parent.updateTab(name: "Engine")
        manager.sessions = [parent]
        manager.select(parent.id)
        defer { for session in manager.sessions { session.cancel() } }
        func record(_ id: UUID) throws -> ChildTab { try requireBusyMerge(store.record(id)) }
        func card(_ id: UUID) -> ChildTab? { parent.messages.last { $0.childResult?.id == id }?.childResult }

        /// Forks `text` from the busy parent; the child commits `edits` and finishes (after
        /// `meanwhile`, which the parent does while the child works).
        func child(_ text: String, edits: [String: String], subject: String,
                   meanwhile: () throws -> Void = {}) async throws -> UUID {
            parent.submitRemote(text, mode: .queue)
            let item = try requireBusyMerge(parent.queued.last)
            let session = try await coordinator.fork(parentID: parent.id, itemID: item.id)
            let backend = try requireBusyMerge(backends[session.id])
            try await waitForJournalTest { backend.prompts.count == 1 }
            let tree = try requireBusyMerge(store.record(session.id)?.worktree)
            for (path, text) in edits { try write(text, tree + "/" + path) }
            git("add", "-A", in: tree)
            git("commit", "-q", "-m", subject, in: tree)
            try meanwhile()
            backend.finish("Done.\n\nSummary: \(subject).")
            return session.id
        }

        parent.submitRemote("Rework the engine", mode: .queue)
        try await waitForJournalTest { parentBackend.prompts.count == 1 }
        precondition(parent.isStreaming && !parent.mergesChildTabsWhenIdle)

        // 1. Clean, and the parent's uncommitted and untracked files aren't involved: it merges now,
        // the parent's work stays exactly as it was, and its running turn hears what changed.
        try write("alpha\nbeta\nparent wip\n", repo + "/b.txt")
        try write("notes\n", repo + "/scratch.txt")
        let before = status()
        let docs = try await child("Add the docs", edits: ["docs.md": "# Docs\n", "a.txt": "one\ntwo\nthree\nfour\nfive!\n"],
                                   subject: "Write the docs page")
        try await waitForJournalTest { store.record(docs)?.state == .merged }
        var current = try record(docs)
        precondition(parent.isStreaming, "it merged while the parent worked")
        precondition(git("log", "-1", "--format=%s") == "Merge child tab: Add the docs" && current.mergeCommit == ChildTabGit.head(repo))
        precondition(read(repo + "/docs.md") == "# Docs\n" && read(repo + "/a.txt").hasSuffix("five!\n"))
        precondition(read(repo + "/b.txt") == "alpha\nbeta\nparent wip\n" && read(repo + "/scratch.txt") == "notes\n"
                     && status() == before, "the parent's work is intact: \(status())")
        precondition(current.statusLine == "Merged into main · 2 files +2 −1" && card(docs)?.state == .merged, current.statusLine)
        precondition(current.mergedWhileParentWorked == true && current.commits?.first?.hasSuffix(" Write the docs page") == true,
                     "\(current.commits ?? [])")
        precondition(!manager.sessions.contains { $0.id == docs }, "a merged child is archived")
        try await waitForJournalTest { parentBackend.injected.count == 1 }
        let note = parentBackend.injected[0]
        precondition(note.hasPrefix("(Cantrip: child tab “Add the docs”") && note.contains("merge commit \(current.mergeCommit!.prefix(9))")
                     && note.contains("Write the docs page") && note.contains("a.txt, docs.md")
                     && note.contains("Your uncommitted changes weren't touched"), note)
        try await waitForJournalTest { store.record(docs)?.reportedState == .merged }
        precondition(store.record(docs)?.needsReport == false, "told once, in the running turn")

        // 2. The merge changes a file the parent has edited: it waits and says which, nothing
        // changes; once the parent commits that file, it merges (still mid-turn).
        try write("ONE\ntwo\nthree\nfour\nfive!\n", repo + "/a.txt")
        let head = ChildTabGit.head(repo)
        let lines = try await child("Tweak line three", edits: ["a.txt": "one\ntwo\nthree!\nfour\nfive!\n"], subject: "Line three")
        try await waitForJournalTest { store.record(lines)?.note != nil }
        current = try record(lines)
        precondition(current.state == .finished && current.note?.hasPrefix("Waiting: the parent tab has uncommitted changes to a.txt, which this merge changes.") == true
                     && current.statusLine == current.note && current.actions == ["retry", "discard", "open"], current.note ?? "nil")
        precondition(ChildTabGit.head(repo) == head && read(repo + "/a.txt") == "ONE\ntwo\nthree\nfour\nfive!\n", "nothing changed")
        try await Task.sleep(nanoseconds: 600_000_000)
        precondition(store.record(lines)?.state == .finished, "unchanged checkout: still waiting")
        git("commit", "-q", "-m", "Capitalize one", "a.txt")
        try await waitForJournalTest { store.record(lines)?.state == .merged }
        precondition(parent.isStreaming && read(repo + "/a.txt") == "ONE\ntwo\nthree!\nfour\nfive!\n"
                     && read(repo + "/b.txt") == "alpha\nbeta\nparent wip\n")
        try await waitForJournalTest { parentBackend.injected.count == 2 }

        // 3. A real conflict: it waits, nothing in the checkout changes, and the choices come at the
        // parent's idle point as before.
        var conflictHead: String?
        var beforeConflict = ""
        let clash = try await child("Rewrite c", edits: ["c.txt": "child\n"], subject: "Child c") {
            try write("parent\n", repo + "/c.txt")
            git("commit", "-q", "-m", "Parent c", "c.txt")
            conflictHead = ChildTabGit.head(repo)
            beforeConflict = status()
        }
        try await waitForJournalTest { store.record(clash)?.note != nil }
        current = try record(clash)
        precondition(current.state == .finished && current.note?.hasPrefix("Waiting: merging it now would conflict in c.txt, so nothing was changed.") == true,
                     current.note ?? "nil")
        precondition(ChildTabGit.head(repo) == conflictHead && status() == beforeConflict
                     && ChildTabGit.operationInProgress(repo) == nil && read(repo + "/c.txt") == "parent\n", "nothing changed")
        parentBackend.finish("Engine reworked.")
        try await waitForJournalTest { store.record(clash)?.state == .conflict }
        current = try record(clash)
        precondition(current.conflictFiles == ["c.txt"] && current.actions.contains("keepParent") && current.heldSignature == nil)
        try coordinator.perform("keepParent", childID: clash)
        try await waitForJournalTest { store.record(clash)?.state == .merged }
        precondition(read(repo + "/c.txt") == "parent\n" && read(repo + "/b.txt") == "alpha\nbeta\nparent wip\n")

        // 4. Staged changes the parent hasn't committed hold it; unstaged again, it merges.
        parent.submitRemote("Profile the engine", mode: .queue)
        try await waitForJournalTest { parentBackend.prompts.count == 2 }
        git("add", "b.txt")
        let staged = try await child("Add a license", edits: ["LICENSE": "MIT\n"], subject: "License")
        try await waitForJournalTest { store.record(staged)?.note != nil }
        precondition(store.record(staged)?.note?.hasPrefix("Waiting: child-busy-demo has staged changes the parent tab hasn't committed (b.txt).") == true,
                     store.record(staged)?.note ?? "nil")
        git("reset", "-q", "b.txt")
        try await waitForJournalTest { store.record(staged)?.state == .merged }
        precondition(read(repo + "/b.txt") == "alpha\nbeta\nparent wip\n" && read(repo + "/LICENSE") == "MIT\n")

        // 5. A git command holds the index: it waits, then merges. This turn can't take messages,
        // so the parent's next message tells it, commits included.
        parentBackend.injects = false
        let told = parentBackend.injected.count
        let lock = repo + "/.git/index.lock"
        try write("", lock)
        let locked = try await child("Add a changelog", edits: ["CHANGELOG.md": "v1\n"], subject: "Changelog")
        try await waitForJournalTest { store.record(locked)?.note != nil }
        precondition(store.record(locked)?.note?.hasPrefix("Waiting: a git command is running in child-busy-demo.") == true,
                     store.record(locked)?.note ?? "nil")
        try files.removeItem(atPath: lock)
        try await waitForJournalTest { store.record(locked)?.state == .merged }
        try await Task.sleep(nanoseconds: 100_000_000)
        current = try record(locked)
        precondition(parentBackend.injected.count == told && current.needsReport, "not told yet")
        parentBackend.finish("Profiled.")
        parent.submitRemote("Ship it", mode: .queue)
        try await waitForJournalTest { parentBackend.prompts.count == 3 }
        precondition(parentBackend.prompts[2].contains("Since your last turn:") && parentBackend.prompts[2].contains(current.contextLine)
                     && current.contextLine.contains("Commits: ") && current.contextLine.contains(" Changelog."),
                     parentBackend.prompts[2])

        // 6. A tab that merges only when idle: a finished child waits for the turn to end.
        try parent.setMergesChildTabsWhenIdle(true)
        let idle = try await child("Add a readme", edits: ["README.md": "hi\n"], subject: "Readme")
        try await waitForJournalTest { store.record(idle)?.state == .finished }
        try await Task.sleep(nanoseconds: 600_000_000)
        current = try record(idle)
        precondition(current.state == .finished && current.note == nil
                     && current.statusLine == "Done; merges into main when the parent tab is idle", current.statusLine)
        // Switched back while it works, the waiting child merges right away.
        try parent.setMergesChildTabsWhenIdle(false)
        try await waitForJournalTest { store.record(idle)?.state == .merged }
        precondition(parent.isStreaming)
        parentBackend.finish("Shipped.")
        print("Child tab merges while the parent works passed")
    }

    private static func requireBusyMerge<T>(_ value: T?, line: UInt = #line) throws -> T {
        guard let value else { preconditionFailure("missing value at line \(line)") }
        return value
    }
}
