import SwiftUI

// Which project tabs may publish Spaces themselves, and who published each version of one
// (/api/v1/home/spaces/publishers and /api/v1/home/spaces/{id}/history). The Mac refuses every
// tab until it's added here, and adding one also takes a yes on the Mac's own screen.

// MARK: - Models

struct CantripSpacePublisherTab: Decodable, Equatable, Identifiable, Sendable {
    var tabID: String
    var title: String
    var open: Bool
    var grantedAt: Date?
    var lastPublishedAt: Date?

    var id: String { tabID }

    private enum Keys: String, CodingKey { case tabID, title, open, grantedAt, lastPublishedAt }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        tabID = try c.decode(String.self, forKey: .tabID)
        title = (try? c.decode(String.self, forKey: .title)) ?? "Tab"
        open = (try? c.decode(Bool.self, forKey: .open)) ?? false
        grantedAt = CantripSpaceSummary.decodeDate(c, .grantedAt)
        lastPublishedAt = CantripSpaceSummary.decodeDate(c, .lastPublishedAt)
    }

    var detail: String {
        var parts: [String] = []
        if let grantedAt { parts.append("Allowed \(grantedAt.formatted(date: .abbreviated, time: .omitted))") }
        if let lastPublishedAt { parts.append("last published \(lastPublishedAt.formatted(.relative(presentation: .named)))") }
        if !open { parts.append("tab closed") }
        return parts.joined(separator: " · ")
    }
}

struct CantripSpacePublishers: Decodable, Equatable, Sendable {
    /// The tab the Mac is asking about on its screen right now.
    struct Asking: Decodable, Equatable, Sendable {
        var tabID: String
        var title: String
        var on: String
    }

    var publishers: [CantripSpacePublisherTab]
    var error: String?
    var asking: Asking?
}

struct CantripSpaceRevision: Decodable, Equatable, Identifiable, Sendable {
    struct Publisher: Decodable, Equatable, Sendable {
        var kind: String
        var name: String
        var tabID: String?
    }

    var bundleRevision: String
    var stateRevision: String
    var at: Date?
    var by: Publisher
    var changes: [String]

    var id: String { bundleRevision + stateRevision + "\(at?.timeIntervalSince1970 ?? 0)" + changes.joined() }

    private enum Keys: String, CodingKey { case bundleRevision, stateRevision, at, by, changes }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        bundleRevision = try c.decode(String.self, forKey: .bundleRevision)
        stateRevision = (try? c.decode(String.self, forKey: .stateRevision)) ?? ""
        at = CantripSpaceSummary.decodeDate(c, .at)
        by = try c.decode(Publisher.self, forKey: .by)
        changes = (try? c.decode([String].self, forKey: .changes)) ?? []
    }

    /// "Page and actions updated", in the words the Spaces screen uses.
    var summary: String {
        if changes.contains("created") { return "Created" }
        let names = changes.compactMap {
            ["page": "page", "details": "name and look", "data": "data sources", "actions": "actions", "state": "saved data"][$0]
        }
        guard !names.isEmpty else { return "Updated" }
        let text = names.formatted(.list(type: .and)) + " updated"
        return text.prefix(1).uppercased() + text.dropFirst()
    }

    var publisherLine: String { by.kind == "tab" ? "Tab “\(by.name)”" : by.name }
}

struct CantripSpaceHistory: Decodable, Equatable, Sendable {
    var history: [CantripSpaceRevision]
}

// MARK: - Requests

extension CantripRemoteAPI {
    func spacePublishers() async throws -> CantripSpacePublishers {
        try await request(path: "/api/v1/home/spaces/publishers")
    }

    func setSpacePublisher(tabID: String, allowed: Bool) async throws -> CantripSpacePublishers {
        try await request(path: "/api/v1/home/spaces/publishers", method: "POST",
                          body: JSONSerialization.data(withJSONObject: ["tabID": tabID, "allowed": allowed]))
    }

    func spaceHistory(id: String) async throws -> CantripSpaceHistory {
        try await request(path: try Self.homeSpacePath(id, "history"))
    }
}

extension CantripRemoteModel {
    func fetchSpacePublishers() async throws -> CantripSpacePublishers {
        try await performHistoryRead { try await $0.spacePublishers() }
    }

    func setSpacePublisher(tabID: String, allowed: Bool) async throws -> CantripSpacePublishers {
        let updated = try await performIndependentWrite { try await $0.setSpacePublisher(tabID: tabID, allowed: allowed) }
        homeSpacePublisherCount = updated.publishers.count
        return updated
    }

    func fetchSpaceHistory(id: String) async throws -> CantripSpaceHistory {
        try await performHistoryRead { try await $0.spaceHistory(id: id) }
    }

    /// Open project tabs, the only ones the Mac lets the user allow.
    var spacePublisherCandidates: [CantripRemoteSession] {
        sessions.filter {
            $0.isCantripHome != true && $0.isFamiliar != true && $0.isSpecialistAgent != true
                && $0.isLocalPrivate != true && $0.isMuse != true
        }
    }
}

// MARK: - Views

/// The Spaces screen's sheets and count for publishing. Its own modifier, because the screen's
/// body is near the limit of what one Release function may keep on an iPhone's 1 MB main stack.
struct CantripSpacePublishingSheets: ViewModifier {
    let remote: CantripRemoteModel
    @Binding var count: Int?
    @Binding var showingPublishers: Bool
    @Binding var historySpace: CantripSpaceSummary?

    func body(content: Content) -> some View {
        content
            .sheet(isPresented: $showingPublishers) { CantripSpacePublishersSheet(remote: remote) }
            .sheet(item: $historySpace) { CantripSpaceHistorySheet(remote: remote, space: $0) }
            .onReceive(remote.$homeSpacePublisherCount.removeDuplicates()) { count = $0 }
    }
}

/// The Spaces screen's way in: how many tabs may publish.
struct CantripSpacePublishersRow: View {
    let count: Int
    let open: () -> Void

    var body: some View {
        Button(action: open) {
            HStack(spacing: 10) {
                Image(systemName: "square.and.arrow.up.on.square")
                    .foregroundStyle(.secondary)
                Text("Tabs That Can Publish")
                    .foregroundStyle(.primary)
                Spacer(minLength: 8)
                Text(count == 0 ? "None" : "\(count)")
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
                Image(systemName: "chevron.right")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.tertiary)
            }
            .font(.subheadline)
            .padding(.horizontal, 13)
            .padding(.vertical, 11)
            .frame(minHeight: 44)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
            .contentShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Tabs That Can Publish")
        .accessibilityValue(count == 0 ? "None" : "\(count)")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("home.spaces.publishers")
    }
}

struct CantripSpacePublishersSheet: View {
    let remote: CantripRemoteModel
    @Environment(\.dismiss) private var dismiss
    @State private var publishers: [CantripSpacePublisherTab]?
    @State private var problem: String?
    @State private var changing: String?
    @State private var asking: CantripSpacePublishers.Asking?
    @State private var tabs: [CantripRemoteSession] = []

    private var candidates: [CantripRemoteSession] {
        let allowed = Set((publishers ?? []).map { $0.tabID.lowercased() })
        return tabs.filter { !allowed.contains($0.id.lowercased()) }
    }

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                }
                if let asking {
                    Label {
                        Text("\(asking.on) is asking whether to allow “\(asking.title)”. Choose Allow on its screen.")
                    } icon: {
                        ProgressView().controlSize(.small)
                    }
                    .font(.subheadline)
                    .accessibilityIdentifier("home.spaces.publishers.asking")
                }
                if let publishers {
                    Section {
                        if publishers.isEmpty {
                            Text("No tab can publish yet.").foregroundStyle(.secondary)
                        }
                        ForEach(publishers) { tab in
                            HStack(spacing: 12) {
                                VStack(alignment: .leading, spacing: 2) {
                                    Text(tab.title)
                                    Text(tab.detail).font(.caption).foregroundStyle(.secondary)
                                }
                                Spacer(minLength: 8)
                                Button("Remove", role: .destructive) { change(tab.tabID, allowed: false) }
                                    .buttonStyle(.bordered)
                                    .disabled(changing != nil)
                                    .accessibilityLabel("Remove \(tab.title)")
                                    .accessibilityIdentifier("home.spaces.publishers.remove.\(tab.tabID)")
                            }
                        }
                        #if os(macOS)
                        PublishersNote("These tabs can create Spaces and update their pages, data and actions without asking Cantrip Home. They can’t delete, pin or unpin one, and a Space’s actions still ask you first.")
                        #endif
                    } footer: {
                        #if !os(macOS)
                        PublishersNote("These tabs can create Spaces and update their pages, data and actions without asking Cantrip Home. They can’t delete, pin or unpin one, and a Space’s actions still ask you first.")
                        #endif
                    }
                    Section {
                        if candidates.isEmpty {
                            Text("No other project tabs are open.").foregroundStyle(.secondary)
                        }
                        ForEach(candidates) { tab in
                            HStack(spacing: 12) {
                                Text(tab.title)
                                Spacer(minLength: 8)
                                Button("Allow") { change(tab.id, allowed: true) }
                                    .buttonStyle(.bordered)
                                    .disabled(changing != nil || asking != nil)
                                    .accessibilityLabel("Allow \(tab.title)")
                                    .accessibilityIdentifier("home.spaces.publishers.allow.\(tab.id)")
                            }
                        }
                        #if os(macOS)
                        PublishersNote("Your Mac asks on its own screen before a tab is allowed. Away from it, use View Mac to answer.")
                        #endif
                    } header: {
                        Text("Allow an Open Tab")
                    } footer: {
                        #if !os(macOS)
                        PublishersNote("Your Mac asks on its own screen before a tab is allowed. Away from it, use View Mac to answer.")
                        #endif
                    }
                } else if problem == nil {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("Tabs That Can Publish")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                tabs = remote.spacePublisherCandidates
                do { show(try await remote.fetchSpacePublishers()) } catch { problem = error.localizedDescription }
            }
            .task(id: asking) { await waitForAnswer() }
        }
        .cantripSpaceSheetSize()
    }

    private func show(_ result: CantripSpacePublishers) {
        publishers = result.publishers
        problem = result.error
        asking = result.asking
    }

    /// Follows the Mac's question until someone answers it or it closes after 90 seconds.
    private func waitForAnswer() async {
        guard let asked = asking else { return }
        while !Task.isCancelled {
            do {
                try await Task.sleep(for: .seconds(2)) // check:allow-timer: polls the Mac's open question, which it closes after 90 s
                let result = try await remote.fetchSpacePublishers()
                guard result.asking != asked else { continue }
                show(result)
                if problem == nil, !result.publishers.contains(where: { $0.tabID.lowercased() == asked.tabID.lowercased() }) {
                    problem = "“\(asked.title)” wasn’t allowed: nobody chose Allow on \(asked.on)."
                }
            } catch is CancellationError {
                return
            } catch {
                asking = nil
                problem = error.localizedDescription
            }
            return
        }
    }

    private func change(_ tabID: String, allowed: Bool) {
        changing = tabID
        Task {
            defer { changing = nil }
            do { show(try await remote.setSpacePublisher(tabID: tabID, allowed: allowed)) } catch { problem = error.localizedDescription }
        }
    }
}

struct CantripSpaceHistorySheet: View {
    let remote: CantripRemoteModel
    let space: CantripSpaceSummary
    @Environment(\.dismiss) private var dismiss
    @State private var history: [CantripSpaceRevision]?
    @State private var problem: String?

    var body: some View {
        NavigationStack {
            List {
                if let problem {
                    Label(problem, systemImage: "exclamationmark.triangle.fill")
                        .font(.subheadline)
                        .foregroundStyle(.orange)
                } else if let history {
                    if history.isEmpty {
                        Text("Nothing recorded yet. The next update to this Space shows here.").foregroundStyle(.secondary)
                    }
                    ForEach(history) { entry in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(entry.summary)
                            Text([entry.publisherLine, entry.at?.formatted(date: .abbreviated, time: .shortened)]
                                .compactMap { $0 }.joined(separator: " · "))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                            Text("Version \(entry.bundleRevision.prefix(8))")
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                } else {
                    ProgressView().frame(maxWidth: .infinity)
                }
            }
            .navigationTitle("\(space.name) History")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
            .task {
                do { history = try await remote.fetchSpaceHistory(id: space.id).history } catch { problem = error.localizedDescription }
            }
        }
        .cantripSpaceSheetSize()
    }
}

private extension View {
    @ViewBuilder
    func cantripSpaceSheetSize() -> some View {
        #if os(iOS)
        presentationDetents([.large]).presentationDragIndicator(.visible)
        #else
        frame(minWidth: 460, minHeight: 420)
        #endif
    }
}

/// What a section means. A Mac list cuts its footers to one line, so there the note is the section's last row.
private struct PublishersNote: View {
    let text: String
    init(_ text: String) { self.text = text }

    var body: some View {
        #if os(macOS)
        Text(text).font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        #else
        Text(text)
        #endif
    }
}
