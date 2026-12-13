import SwiftUI

struct CantripBuildSnapshot: Decodable {
    var repositories: [CantripBuildRepository]
    var isRefreshing: Bool
    var error: String?
    /// Actionable CI failures and PR review comments for one-tap `Fix in Tab` & opt-in PR auto-queue.
    var autoHeal: CantripGitHubAutoHealSnapshot? = nil

    init(
        repositories: [CantripBuildRepository],
        isRefreshing: Bool,
        error: String? = nil,
        autoHeal: CantripGitHubAutoHealSnapshot? = nil
    ) {
        self.repositories = repositories
        self.isRefreshing = isRefreshing
        self.error = error
        self.autoHeal = autoHeal
    }

    var entries: [CantripBuildEntry] {
        repositories.flatMap { repository in
            repository.jobs.map { CantripBuildEntry(repository: repository, job: $0) }
        }.sorted { ($0.job.createdAt, $0.id) < ($1.job.createdAt, $1.id) }
    }

    var isComplete: Bool {
        error == nil && !repositories.isEmpty
            && repositories.allSatisfy { !$0.isStale }
    }

    func buildQueue(canEstimate: Bool = true) -> [CantripBuildQueueItem] {
        let pending = entries.filter { !$0.job.isRunning && $0.job.status != "completed" }
            .map { (entry: $0, readiness: $0.queueReadiness) }
            .sorted {
                ($0.readiness.rawValue, $0.entry.job.createdAt, $0.entry.id)
                    < ($1.readiness.rawValue, $1.entry.job.createdAt, $1.entry.id)
            }
        let nextID = canEstimate && isComplete
            ? pending.first(where: { $0.readiness.canStartNext })?.entry.id : nil
        return pending.enumerated().map { index, item in
            CantripBuildQueueItem(entry: item.entry, position: index + 1, isUpNext: item.entry.id == nextID)
        }
    }
}

enum CantripBuildQueueReadiness: Int {
    case ready, runnerBusy, blocked, unknown

    var canStartNext: Bool { self == .ready || self == .runnerBusy }
}

struct CantripBuildQueueItem: Identifiable {
    let entry: CantripBuildEntry
    let position: Int
    let isUpNext: Bool
    var id: String { entry.id }
}

struct CantripBuildRepository: Decodable, Identifiable {
    let repository: String
    let app: String
    let runner: String
    let runnerStatus: String
    let busy: Bool
    let checkedAt: String?
    let jobs: [CantripBuildJob]
    let warning: String?
    var id: String { repository }
    var checkedDate: Date? { checkedAt.flatMap { ISO8601DateFormatter().date(from: $0) } }
    var isStale: Bool {
        warning != nil || checkedDate.map { Date().timeIntervalSince($0) > 120 } ?? true
    }
}

struct CantripBuildJob: Decodable, Identifiable {
    let id: String
    let workflow: String
    let title: String
    let number: Int
    let attempt: Int
    let branch: String
    let commit: String
    let status: String
    let job: String
    let step: String?
    let createdAt: String
    let startedAt: String?
    let url: String
    let assignment: String

    var isRunning: Bool { assignment == "assigned" && status == "in_progress" }
    var isWorkflowWait: Bool { assignment == "workflow" }
    var statusTitle: String {
        if isWorkflowWait { return "Workflow waiting" }
        switch status {
        case "in_progress": return isRunning ? "Running" : "Awaiting runner"
        case "queued": return "Queued"
        case "waiting": return "Waiting"
        case "pending": return "Pending"
        case "requested": return "Requested"
        default: return status.replacingOccurrences(of: "_", with: " ").capitalized
        }
    }
}

struct CantripBuildEntry: Identifiable {
    let repository: CantripBuildRepository
    let job: CantripBuildJob
    var id: String { job.id }

    var queueReadiness: CantripBuildQueueReadiness {
        guard !repository.isStale else { return .unknown }
        guard ["assigned", "eligible"].contains(job.assignment),
              ["queued", "in_progress"].contains(job.status),
              repository.runnerStatus == "online" else { return .blocked }
        return repository.busy || repository.jobs.contains(where: \.isRunning) ? .runnerBusy : .ready
    }

    var queueReason: String {
        switch queueReadiness {
        case .ready:
            return "Runner available: \(repository.runner)"
        case .runnerBusy:
            return "Waiting for \(repository.runner) to finish its current work"
        case .unknown:
            return "Queue position is provisional; runner data is stale or unavailable"
        case .blocked:
            if job.isWorkflowWait {
                return "Waiting for workflow jobs; runner eligibility is not yet known"
            }
            if repository.runnerStatus != "online" {
                return "Runner \(repository.runner) is \(repository.runnerStatus); cannot predict its start"
            }
            return "Waiting on GitHub; approval, concurrency, or dependencies may need to clear"
        }
    }

    var githubURL: URL? {
        guard let url = URL(string: job.url), url.scheme == "https",
              url.host == "github.com", url.user == nil, url.password == nil,
              url.port == nil,
              url.path.hasPrefix("/\(repository.repository)/actions/runs/") else { return nil }
        return url
    }
}

@MainActor
final class GitHubBuildsModel: ObservableObject {
    @Published private(set) var snapshot: CantripBuildSnapshot?
    @Published private(set) var error: String?
    @Published private(set) var isLoading = false

    func refresh(_ load: () async throws -> CantripBuildSnapshot) async {
        guard !isLoading else { return }
        isLoading = true
        defer { isLoading = false }
        do {
            let value = try await load()
            try Task.checkCancellation()
            snapshot = value
            error = nil
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
        }
    }
}

struct GitHubBuildsView: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var remote: CantripRemoteModel
    @StateObject private var model = GitHubBuildsModel()
    @State private var fixingItemID: String?
    @State private var actionNotice: String?
    @State private var actionError: String?
    @State private var updatingAutoQueue = false

    var body: some View {
        NavigationStack {
            List {
                statusSection
                if let snapshot = model.snapshot {
                    if let autoHeal = snapshot.autoHeal {
                        GitHubAutoHealSection(
                            autoHeal: autoHeal,
                            fixingItemID: fixingItemID,
                            updatingAutoQueue: updatingAutoQueue,
                            actionNotice: actionNotice,
                            actionError: actionError,
                            onFixInTab: { item in Task { await fixInTab(item) } },
                            onDismiss: { item in Task { await dismissHealItem(item) } },
                            onToggleAutoQueue: { enabled in Task { await toggleAutoQueue(enabled) } }
                        )
                    }
                    let entries = snapshot.entries
                    buildSection("Building now", entries: entries.filter { $0.job.isRunning })
                    GitHubBuildQueueSection(snapshot: snapshot, hasLoadError: model.error != nil)
                    if entries.isEmpty && snapshot.isComplete && model.error == nil
                        && !snapshot.repositories.contains(where: \.busy) {
                        Section {
                            Label("No active builds reported", systemImage: "checkmark.circle")
                            Text("None of the monitored runners have running or queued jobs in the latest snapshot.")
                                .font(.caption).foregroundStyle(.secondary)
                        }
                    }
                    if !snapshot.repositories.isEmpty {
                        Section("Runners") {
                            ForEach(snapshot.repositories) { repository in
                                runnerRow(repository)
                            }
                        }
                    }
                }
            }
            .navigationTitle("GitHub Builds")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Done") { dismiss() }
                }
                ToolbarItem(placement: .topBarLeading) {
                    Button { Task { await refresh() } } label: {
                        Image(systemName: "arrow.clockwise")
                    }
                    .disabled(model.isLoading)
                    .accessibilityLabel("Refresh GitHub builds")
                }
            }
            .refreshable { await refresh() }
            .task(id: scenePhase) {
                guard scenePhase == .active else { return }
                while !Task.isCancelled {
                    await refresh()
                    do {
                        try await Task.sleep(for: .seconds(model.snapshot?.isRefreshing == true ? 3 : 10))
                    } catch { return }
                }
            }
        }
    }

    private var statusSection: some View {
        Section {
            if model.isLoading || model.snapshot?.isRefreshing == true {
                HStack(spacing: 10) {
                    ProgressView()
                    Text("Checking GitHub builds...").font(.subheadline)
                }
            }
            if let error = model.error ?? model.snapshot?.error {
                Label(error, systemImage: "exclamationmark.triangle")
                    .foregroundStyle(.orange)
                if error.contains("gh auth login") {
                    Text("Sign in from Settings › Tools & sign-ins › GitHub on your Mac.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                if model.snapshot != nil {
                    Text("Showing the last snapshot; build and runner states may be out of date.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            Text("Read-only view across your apps. The Mac checks GitHub at most once a minute while this screen is open.")
                .font(.caption).foregroundStyle(.secondary)
        }
    }

    @ViewBuilder
    private func buildSection(_ title: String, entries: [CantripBuildEntry]) -> some View {
        if !entries.isEmpty {
            Section("\(title) (\(entries.count))") {
                ForEach(entries) { entry in
                    GitHubBuildRow(entry: entry)
                }
            }
        }
    }

    private func runnerRow(_ repository: CantripBuildRepository) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(repository.app).font(.headline)
            Text(repository.runner).font(.subheadline)
            Text(repository.repository).font(.caption).foregroundStyle(.secondary)
            Label(
                repository.isStale ? "Status unavailable / stale" :
                    "\(repository.runnerStatus.capitalized) - \(repository.busy ? "Busy" : "Idle")",
                systemImage: repository.isStale ? "exclamationmark.triangle" : "desktopcomputer"
            )
            .font(.caption)
            .foregroundStyle(repository.isStale || repository.runnerStatus != "online" ? Color.orange : Color.secondary)
            if let warning = repository.warning {
                Text(warning).font(.caption).foregroundStyle(.orange)
            }
            if repository.busy && !repository.jobs.contains(where: \.isRunning) && !repository.isStale {
                Text("Runner reports busy; GitHub has not reported a matching running job yet.")
                    .font(.caption).foregroundStyle(.secondary)
            }
            if let checked = repository.checkedDate {
                HStack(spacing: 4) {
                    Text("Checked")
                    Text(checked, style: .relative)
                    Text("ago")
                }
                .font(.caption2).foregroundStyle(.secondary)
            }
        }
        .padding(.vertical, 4)
    }

    private func refresh() async {
        await model.refresh { try await remote.githubBuilds() }
    }

    private func fixInTab(_ item: CantripGitHubAutoHealItem) async {
        fixingItemID = item.id
        actionError = nil
        actionNotice = nil
        defer { fixingItemID = nil }
        do {
            let res = try await remote.fixGitHubItem(itemID: item.id, sessionID: item.owningSessionID)
            actionNotice = "Queued fix in “\(res.sessionTitle)”."
            await refresh()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func dismissHealItem(_ item: CantripGitHubAutoHealItem) async {
        actionError = nil
        actionNotice = nil
        do {
            _ = try await remote.dismissGitHubItem(itemID: item.id)
            await refresh()
        } catch {
            actionError = error.localizedDescription
        }
    }

    private func toggleAutoQueue(_ enabled: Bool) async {
        updatingAutoQueue = true
        actionError = nil
        actionNotice = nil
        defer { updatingAutoQueue = false }
        do {
            _ = try await remote.setGitHubAutoQueuePR(enabled)
            await refresh()
        } catch {
            actionError = error.localizedDescription
        }
    }
}

struct GitHubAutoHealSection: View {
    let autoHeal: CantripGitHubAutoHealSnapshot
    let fixingItemID: String?
    let updatingAutoQueue: Bool
    let actionNotice: String?
    let actionError: String?
    let onFixInTab: (CantripGitHubAutoHealItem) -> Void
    let onDismiss: (CantripGitHubAutoHealItem) -> Void
    let onToggleAutoQueue: (Bool) -> Void

    var body: some View {
        Section {
            Toggle(
                "Auto-queue non-main PR fixes (this Mac)",
                isOn: Binding(
                    get: { autoHeal.autoQueuePRBranches },
                    set: { onToggleAutoQueue($0) }
                )
            )
            .disabled(updatingAutoQueue)
            .accessibilityIdentifier("githubBuilds.autoQueuePRToggle")

            if let actionNotice {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "checkmark.circle.fill")
                        .foregroundStyle(.green)
                    Text(actionNotice)
                        .foregroundStyle(.primary)
                }
                .font(.caption)
            }
            if let actionError {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                    Text(actionError)
                        .foregroundStyle(.primary)
                }
                .font(.caption)
            }

            if autoHeal.items.isEmpty {
                Text("No failed CI checks or open PR review comments waiting for action.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                ForEach(autoHeal.items) { item in
                    GitHubAutoHealRow(
                        item: item,
                        isFixing: fixingItemID == item.id,
                        onFixInTab: { onFixInTab(item) },
                        onDismiss: { onDismiss(item) }
                    )
                }
            }
        } header: {
            Text(autoHeal.items.isEmpty ? "CI & PR Auto-Heal" : "Needs attention (\(autoHeal.items.count))")
        } footer: {
            Text("Applies across all monitored repositories on this Mac. Fix in Tab queues compacted diagnostics in the owning project tab. Auto-queueing only targets same-repository non-main PR branches checked out at the failing commit (trusted collaborator comments, max 2 attempts per SHA).")
        }
    }
}

struct GitHubAutoHealRow: View {
    let item: CantripGitHubAutoHealItem
    let isFixing: Bool
    let onFixInTab: () -> Void
    let onDismiss: () -> Void

    @Environment(\.colorScheme) private var colorScheme

    private var buttonMinHeight: CGFloat {
        #if os(iOS)
        return 44
        #else
        return 32
        #endif
    }

    private var badgeTint: Color {
        if item.isCIFailure {
            return colorScheme == .light
                ? Color(red: 0.72, green: 0.14, blue: 0.14)
                : Color(red: 0.98, green: 0.46, blue: 0.46)
        }
        return colorScheme == .light
            ? Color(red: 0.08, green: 0.36, blue: 0.78)
            : Color(red: 0.48, green: 0.72, blue: 1.0)
    }

    private var fixButton: some View {
        Button(action: onFixInTab) {
            HStack(spacing: 6) {
                if isFixing {
                    ProgressView().controlSize(.small)
                } else {
                    Image(systemName: "wrench.and.screwdriver.fill")
                }
                Text(item.dispatched ? "Queue Again" : "Fix in Tab")
            }
            .frame(minHeight: buttonMinHeight)
        }
        .buttonStyle(.borderedProminent)
        .disabled(isFixing || item.owningSessionID == nil)
        .accessibilityIdentifier("githubBuilds.fixInTab.\(item.id)")
    }

    private var dismissButton: some View {
        Button(role: .destructive, action: onDismiss) {
            Text("Dismiss")
                .frame(minHeight: buttonMinHeight)
        }
        .buttonStyle(.bordered)
        .disabled(isFixing)
        .accessibilityIdentifier("githubBuilds.dismiss.\(item.id)")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label(
                    item.isCIFailure ? "CI Failure" : "PR Review",
                    systemImage: item.isCIFailure ? "xmark.octagon.fill" : "text.bubble.fill"
                )
                .font(.caption.weight(.semibold))
                .foregroundStyle(badgeTint)
                Spacer()
                if item.dispatched {
                    Text(item.autoQueued ? "Auto-queued (\(item.autoFixAttemptForSHA)/\(item.maxAutoFixPerSHA))" : "Queued")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                }
            }

            Text(item.app).font(.headline)
            Text(item.title).font(.subheadline.weight(.medium))
            Text(item.subtitle).font(.caption).foregroundStyle(.secondary)
            Text("\(item.branch) · \(String(item.commit.prefix(7)))"
                 + (item.prNumber.map { " · PR #\($0)" } ?? ""))
                .font(.caption.monospaced())
                .foregroundStyle(.secondary)

            Text(item.compactedDiagnostic)
                .font(.caption2.monospaced())
                .lineLimit(5)
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.secondary.opacity(0.10), in: RoundedRectangle(cornerRadius: 8))
                .textSelection(.enabled)

            if let tabTitle = item.owningSessionTitle {
                Label("Tab: \(tabTitle)", systemImage: "macwindow")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "folder.badge.questionmark")
                        .foregroundStyle(.orange)
                    Text("Open a project tab in \(item.repository) to fix directly.")
                        .foregroundStyle(.primary)
                }
                .font(.caption)
            }

            ViewThatFits(in: .horizontal) {
                HStack(spacing: 10) {
                    fixButton
                    dismissButton
                    Spacer(minLength: 4)
                    if let url = item.githubURL {
                        Link(destination: url) {
                            Image(systemName: "arrow.up.right.square")
                                .frame(minWidth: buttonMinHeight, minHeight: buttonMinHeight)
                        }
                        .accessibilityLabel("Open in GitHub")
                    }
                }
                VStack(alignment: .leading, spacing: 8) {
                    fixButton
                    HStack(spacing: 10) {
                        dismissButton
                        if let url = item.githubURL {
                            Link(destination: url) {
                                Label("Open in GitHub", systemImage: "arrow.up.right.square")
                                    .frame(minHeight: buttonMinHeight)
                            }
                        }
                    }
                }
            }
            .padding(.top, 2)
        }
        .padding(.vertical, 4)
    }
}

struct GitHubBuildQueueSection: View {
    let snapshot: CantripBuildSnapshot
    var hasLoadError = false

    var body: some View {
        let queue = snapshot.buildQueue(canEstimate: !hasLoadError)
        let isComplete = snapshot.isComplete && !hasLoadError
        Section {
            if !isComplete {
                Label("Queue may be incomplete or out of date. Up next is unavailable.",
                      systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            if queue.isEmpty {
                Text(isComplete ? "No queued builds reported across your apps."
                     : "Waiting for a complete queue snapshot.")
                    .font(.subheadline).foregroundStyle(.secondary)
            } else {
                if isComplete && !queue.contains(where: \.isUpNext) {
                    Text("Up next is unknown until a runner is online and GitHub releases eligible work.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                ForEach(queue) { item in
                    GitHubBuildRow(entry: item.entry, queuePosition: item.position, isUpNext: item.isUpNext)
                }
            }
        } header: {
            Text("Build queue (\(queue.count))")
        } footer: {
            Text("One queue across all apps. Estimated order: available runners, busy runners, then other waits; oldest workflow first within each group. Numbers are estimated positions, not GitHub scheduling guarantees. Separate runners can start in parallel.")
        }
    }
}

struct GitHubBuildRow: View {
    let entry: CantripBuildEntry
    var queuePosition: Int?
    var isUpNext = false

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let queuePosition {
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Text("#\(queuePosition)")
                        .font(.subheadline.monospacedDigit().bold())
                        .accessibilityLabel("Estimated queue position \(queuePosition)")
                    if isUpNext {
                        Text("Up next (estimated)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(Color.accentColor)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            Text(entry.repository.app).font(.headline)
            Label(entry.job.statusTitle, systemImage: entry.job.isRunning ? "hammer.fill" : "clock")
                .font(.caption.weight(.semibold))
                .foregroundStyle(entry.job.isRunning ? Color.accentColor : Color.secondary)
            if queuePosition != nil {
                Text(entry.queueReason).font(.caption).foregroundStyle(.secondary)
            }
            if entry.repository.isStale {
                Label("Last known state - data is stale", systemImage: "exclamationmark.triangle")
                    .font(.caption).foregroundStyle(.orange)
            }
            Text("\(entry.job.workflow) #\(entry.job.number) - attempt \(entry.job.attempt)")
                .font(.subheadline)
            Text(entry.job.job).font(.subheadline.weight(.medium))
            if let step = entry.job.step {
                Text("Current step: \(step)").font(.subheadline)
            }
            if entry.job.title != entry.job.workflow {
                Text(entry.job.title).font(.caption).foregroundStyle(.secondary)
            }
            Text("\(entry.job.branch) - \(String(entry.job.commit.prefix(7)))")
                .font(.caption.monospaced()).foregroundStyle(.secondary)
            Text(assignmentText).font(.caption).foregroundStyle(.secondary)
            if let started = (entry.job.isRunning ? entry.job.startedAt : entry.job.createdAt)
                .flatMap({ ISO8601DateFormatter().date(from: $0) }) {
                HStack(spacing: 4) {
                    Text(entry.job.isRunning ? "Started" : "Workflow created")
                    Text(started, style: .relative)
                    Text("ago")
                }
                .font(.caption).foregroundStyle(.secondary)
            }
            if let url = entry.githubURL {
                Link(destination: url) {
                    Label("Open in GitHub", systemImage: "arrow.up.right.square")
                        .font(.subheadline)
                }
                .padding(.top, 2)
            }
        }
        .padding(.vertical, 4)
        .textSelection(.enabled)
    }

    private var assignmentText: String {
        switch entry.job.assignment {
        case "assigned": return "Runner: \(entry.repository.runner)"
        case "eligible": return "Eligible for \(entry.repository.runner); not yet assigned"
        default: return "Repository workflow; runner eligibility not yet known"
        }
    }
}
