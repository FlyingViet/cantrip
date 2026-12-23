import SwiftUI

/// Which Mac of a cluster runs a tab. Nil on a tab the paired Mac runs itself, and from Macs without a cluster.
struct CantripTabDevice: Codable, Equatable {
    enum State: String, Codable {
        case moving, failed, unknown
        init(from decoder: Decoder) throws { self = State(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown }
    }

    var id: String? = nil
    var name: String? = nil
    /// Nil on a tab the paired Mac runs itself.
    var online: Bool? = nil
    var state: State? = nil
    /// The device it is moving to, or couldn't move to.
    var to: String? = nil
    var message: String? = nil

    var isMoving: Bool { state == .moving }
}

struct CantripClusterDevice: Codable, Equatable, Identifiable {
    let id: String
    let name: String
    /// In the tab list: the paired Mac. In a tab's choices: where the tab runs.
    var current: Bool? = nil
    var eligible: Bool? = nil
    var reason: String? = nil
}

/// `GET /api/v1/sessions/<id>/placement`.
struct CantripTabPlacement: Decodable, Equatable {
    var devices: [CantripClusterDevice] = []
    var moving: Bool? = nil
    /// It still works where it is, until its next step: choosing that device calls the move off.
    var canStay: Bool? = nil
    /// Why the tab stays where it is, whichever device is picked.
    var reason: String? = nil
}

extension CantripRemoteAPI {
    func placement(sessionID: String) async throws -> CantripTabPlacement {
        try await request(path: "/api/v1/sessions/\(sessionID)/placement")
    }

    func moveSession(id: String, toDevice device: String) async throws {
        struct Started: Decodable { let moving: Bool }
        let _: Started = try await request(path: "/api/v1/sessions/\(id)/placement", method: "POST",
                                           body: try JSONSerialization.data(withJSONObject: ["deviceID": device]))
    }
}

extension CantripRemoteModel {
    /// Asks the Mac to move a tab; one that works moves at its next step. It answers at once; the tab's row shows how the move goes.
    @discardableResult
    func moveTab(_ id: String, toDevice device: String) async -> Bool {
        guard await mutate(prepare: { _ in }, { api, _ in try await api.moveSession(id: id, toDevice: device); return true }) != nil else { return false }
        await refreshNow()
        return true
    }
}

/// The tab whose device is being picked (`model.devicePrompt`).
struct CantripDevicePrompt: Identifiable, Equatable { let id: String }

/// Runs On: the devices this tab can run on, and why another one can't take it.
struct CantripTabDeviceSheet: View {
    @ObservedObject var model: CantripRemoteModel
    let sessionID: String
    /// Stands in for the Mac's answer on the UI test screen.
    var read: (() -> CantripTabPlacement)? = nil
    @Environment(\.dismiss) private var dismiss
    @State private var placement: CantripTabPlacement?
    @State private var target: String?
    @State private var problem: String?

    private var session: CantripRemoteSession? { model.sessions.first { $0.id == sessionID } }
    private var isMoving: Bool { target != nil || session?.device?.isMoving == true || placement?.moving == true }
    private var isWorking: Bool { session?.isStreaming == true }
    private var isChecking: Bool { session?.isRunningChecks == true }
    private struct Watched: Equatable { var device: CantripTabDevice?; var working: Bool; var checking: Bool }

    var body: some View {
        NavigationStack {
            List {
                if let placement {
                    Section {
                        ForEach(placement.devices) { row($0, pinned: placement.reason != nil) }
                    } footer: {
                        Text(footer(placement))
                    }
                } else if problem == nil {
                    HStack { ProgressView(); Text("Checking your devices…").foregroundStyle(.secondary) }
                }
                if let text = problem ?? failure {
                    Label(text, systemImage: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityIdentifier("tab-device.problem")
                }
            }
            .navigationTitle("Runs On")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
        .presentationDetents([.medium, .large])
        .task(id: Watched(device: session?.device, working: isWorking, checking: isChecking)) { await load() }
    }

    private var failure: String? {
        guard session?.device?.state == .failed else { return nil }
        return session?.device?.message ?? "The tab couldn't move. It still runs where it was."
    }

    private func footer(_ placement: CantripTabPlacement) -> String {
        if let device = session?.device, device.isMoving, placement.canStay == true { return "Moving to \(device.to ?? "the other device") at its next step." }
        if let device = session?.device, device.isMoving { return "Moving to \(device.to ?? "the other device"). \(device.message.map { "\($0)…" } ?? "")" }
        if let reason = placement.reason { return reason }
        if isChecking { return "This tab\u{2019}s checks are running. Wait until they are done, then move it." }
        if isWorking { return "This tab is working. It moves at its next step and goes on there." }
        return "The tab moves with its conversation and its project, including changes you haven\u{2019}t committed. Ignored files stay where they are."
    }

    private func row(_ device: CantripClusterDevice, pinned: Bool) -> some View {
        let here = device.current == true, stays = here && isMoving && target == nil && placement?.canStay == true
        let available = stays || device.eligible == true && !isMoving && !isChecking && !here
        return Group {
            if available {
                Button {
                    Task {
                        (target, problem) = (device.id, nil)
                        if await !model.moveTab(sessionID, toDevice: device.id) { problem = model.errorMessage ?? "The tab couldn't move." }
                        target = nil
                        await load()
                    }
                } label: { rowLabel(device, here: here, available: available, pinned: pinned) }
                    .buttonStyle(.plain)
                    .accessibilityHint(stays ? "Keeps this tab here." : "Moves this tab there.")
            } else {
                // Not a disabled button: that would dim the reason, which is what there is to read.
                rowLabel(device, here: here, available: available, pinned: pinned)
                    .accessibilityElement(children: .combine)
                    .accessibilityAddTraits(here ? [.isSelected] : [])
            }
        }
        .accessibilityIdentifier("tab-device.\(device.id)")
    }

    private func rowLabel(_ device: CantripClusterDevice, here: Bool, available: Bool, pinned: Bool) -> some View {
        HStack(spacing: 12) {
            Image(systemName: "desktopcomputer").foregroundStyle(.secondary).frame(width: 24)
            VStack(alignment: .leading, spacing: 2) {
                Text(device.name).foregroundStyle(here || available ? .primary : .secondary)
                if here {
                    Text(available ? "Runs here now. Select to keep it here." : "Runs here now").font(.subheadline).foregroundStyle(.secondary)
                } else if !pinned, let reason = device.reason {
                    Text(reason).font(.subheadline).foregroundStyle(.secondary)
                }
            }
            Spacer(minLength: 8)
            if target == device.id || (session?.device?.isMoving == true && session?.device?.to == device.name) {
                ProgressView()
            } else if here {
                Image(systemName: "checkmark").foregroundStyle(.tint).accessibilityHidden(true)
            }
        }
        .frame(minHeight: 44)
        .contentShape(Rectangle())
    }

    private func load() async {
        if let read { placement = read(); return }
        do {
            placement = try await model.performHistoryRead { try await $0.placement(sessionID: sessionID) }
            problem = nil
        } catch is CancellationError {
        } catch { problem = error.localizedDescription }
    }
}
