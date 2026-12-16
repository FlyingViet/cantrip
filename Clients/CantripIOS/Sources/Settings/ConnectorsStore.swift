import SwiftUI

@MainActor
final class ConnectorsStore: ObservableObject {
    @Published private(set) var snapshot: CantripMCPSnapshot?
    @Published private(set) var error: String?
    @Published private(set) var working = false
    let tabID: String?
    private let remote: CantripRemoteModel?
    private let identity: UUID?
    private var generation = 0

    init(remote: CantripRemoteModel, tabID: String?) {
        self.remote = remote
        self.tabID = tabID
        identity = remote.usageIdentity
    }

    #if DEBUG
    init(preview: CantripMCPSnapshot) {
        snapshot = preview
        remote = nil
        tabID = nil
        identity = nil
    }
    #endif

    private func checkHost(_ remote: CantripRemoteModel) -> Bool {
        guard remote.usageIdentity != identity else { return true }
        snapshot = nil
        error = "The selected Mac changed. Close Connectors and try again."
        return false
    }

    func load() async {
        guard let remote, !working, checkHost(remote) else { return }
        generation += 1
        let ticket = generation
        do {
            let update = try await remote.mcpServers(tab: tabID)
            guard generation == ticket, !Task.isCancelled, checkHost(remote) else { return }
            snapshot = update
            error = nil
        } catch {
            guard generation == ticket, !Task.isCancelled else { return }
            self.error = error.localizedDescription
        }
    }

    func perform(_ body: [String: Any], completed: @escaping (CantripMCPSnapshot) -> Void = { _ in }) {
        guard !working, let remote, checkHost(remote) else { return }
        // A pre-write GET arriving after the action mustn't bring back a removed account.
        generation += 1
        working = true
        error = nil
        Task {
            defer { working = false }
            guard checkHost(remote) else { return }
            guard var update = await remote.mcpAction(body) else {
                error = remote.errorMessage ?? "The Mac didn’t confirm this change. Check the account before trying again."
                return
            }
            guard checkHost(remote) else { return }
            // POST has no tab query. Retain its exclusions until the next tab-specific refresh.
            if tabID != nil { update.tabDisabled = snapshot?.tabDisabled }
            snapshot = update
            completed(update)
        }
    }

    func observeSignIn() async {
        while !Task.isCancelled, snapshot?.accounts.contains(where: { $0.state?.isActive == true }) == true {
            do {
                try await Task.sleep(for: .seconds(2)) // check:allow-timer: poll only during the Mac's interactive OAuth flow
            } catch { return }
            await load()
            if error != nil { return }
        }
    }
}

enum ConnectorReviewTarget: Identifiable {
    case add(ConnectorListing)
    case custom
    case account(CantripMCPServer)

    var id: String {
        switch self {
        case .add(let listing): "add.\(listing.id)"
        case .custom: "custom"
        case .account(let server): "account.\(server.name)"
        }
    }

    var listing: ConnectorListing? {
        switch self {
        case .add(let listing): listing
        case .custom: nil
        case .account(let server): server.connector?.listing
        }
    }
}

struct ConnectorFeedback: View {
    @ObservedObject var store: ConnectorsStore

    var body: some View {
        if store.working {
            ProgressView("Waiting for your Mac…")
        } else if let error = store.error {
            VStack(alignment: .leading, spacing: 6) {
                Label(error, systemImage: "exclamationmark.triangle")
                    .fixedSize(horizontal: false, vertical: true)
                Button("Refresh Status") { Task { await store.load() } }
                    .buttonStyle(.bordered)
            }
            .onAppear { AccessibilityNotification.Announcement(error).post() }
        }
    }
}
