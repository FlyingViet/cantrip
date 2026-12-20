import SwiftUI

/// Pip's round-ups and each bot's autonomy, as the Mac reports them (`/api/v1/familiar/roundups`).
struct FamiliarRoundUpSnapshot: Decodable, Equatable {
    struct Item: Decodable, Equatable, Identifiable {
        var id: String
        var kind: String
        var at: String
        var title: String
        var body: String
        var notes: Int
        var pushed: Bool
    }

    var morningHour: Int
    var eveningHour: Int
    var dailyLimit: Int
    var sentToday: Int
    var held: Int
    var recent: [Item]
    var autonomy: [String: String]
    var defaultAutonomy: String

    func level(for residentID: String) -> FamiliarAutonomyLevel {
        FamiliarAutonomyLevel(rawValue: autonomy[residentID] ?? defaultAutonomy) ?? .knock
    }
}

/// Mirrors the host's `FamiliarAutonomy`.
enum FamiliarAutonomyLevel: String, CaseIterable, Identifiable {
    case knock, roundUps, quiet
    var id: String { rawValue }

    var title: String {
        switch self {
        case .knock: return "Knock when urgent"
        case .roundUps: return "Round-ups only"
        case .quiet: return "Quiet"
        }
    }

    func detail(_ name: String, pip: String) -> String {
        switch self {
        case .knock: return "\(name) can notify you about urgent things; the rest waits for \(pip)’s round-up."
        case .roundUps: return "\(name) never notifies on its own; \(pip) brings its notes to the round-up."
        case .quiet: return "\(name)’s notes stay in the app. No notifications, not in round-ups."
        }
    }
}

extension CantripRemoteAPI {
    func fetchFamiliarRoundUps() async throws -> FamiliarRoundUpSnapshot {
        try await request(path: "/api/v1/familiar/roundups")
    }

    func setFamiliarAutonomy(bot: String, level: FamiliarAutonomyLevel) async throws -> FamiliarRoundUpSnapshot {
        let body = try JSONSerialization.data(withJSONObject: ["bot": bot, "level": level.rawValue])
        return try await request(path: "/api/v1/familiar/roundups/autonomy", method: "POST", body: body)
    }
}

@MainActor
final class IslandRoundUpsModel: ObservableObject {
    enum Phase: Equatable { case loading, ready(FamiliarRoundUpSnapshot), unavailable(String) }
    @Published private(set) var phase: Phase = .loading
    @Published private(set) var saving: String?

    func load(_ remote: CantripRemoteModel) async {
        guard remote.isConfigured else {
            phase = .unavailable("Pair Familiar with your Mac to set up round-ups.")
            return
        }
        do {
            phase = .ready(try await remote.performAuthenticated(allowFallback: false) { try await $0.fetchFamiliarRoundUps() })
        } catch {
            phase = .unavailable("Your Mac’s Cantrip doesn’t have round-ups yet. Update Cantrip on the Mac to set them up.")
        }
    }

    func set(_ level: FamiliarAutonomyLevel, for residentID: String, remote: CantripRemoteModel) async {
        saving = residentID
        defer { saving = nil }
        do {
            phase = .ready(try await remote.performAuthenticated(allowFallback: false) {
                try await $0.setFamiliarAutonomy(bot: residentID, level: level)
            })
        } catch {
            remote.errorMessage = "Couldn’t save: \(error.localizedDescription)"
        }
    }
}

/// Island settings: who may get your attention, and what Pip's round-ups have carried.
struct IslandRoundUpsSection: View {
    @ObservedObject var model: IslandRoundUpsModel
    let remote: CantripRemoteModel
    let residents: [IslandResident]
    let pipName: String

    private static func hour(_ h: Int) -> String {
        var c = DateComponents(); c.hour = h
        let date = Calendar.current.date(from: c) ?? Date()
        return date.formatted(.dateTime.hour())
    }

    var body: some View {
        switch model.phase {
        case .loading:
            Section("Getting your attention") {
                HStack { ProgressView(); Text("Asking your Mac…").foregroundStyle(.secondary) }
            }
        case .unavailable(let reason):
            Section("Getting your attention") {
                Text(reason).foregroundStyle(.secondary)
                    .accessibilityIdentifier("island.roundups.unavailable")
            }
        case .ready(let snap):
            Section {
                ForEach(residents) { r in
                    autonomyRow(r, level: snap.level(for: r.id))
                }
            } header: {
                Text("Getting your attention")
            } footer: {
                Text("\(pipName)’s round-ups come at \(Self.hour(snap.morningHour)) and \(Self.hour(snap.eveningHour)). At most \(snap.dailyLimit) notifications a day, none from \(Self.hour(snap.eveningHour)) to \(Self.hour(snap.morningHour)); anything that waits goes into the \(Self.hour(snap.morningHour)) round-up.")
            }
            Section("Round-ups") {
                LabeledContent("Notifications today", value: "\(snap.sentToday) of \(snap.dailyLimit)")
                    .accessibilityIdentifier("island.roundups.sent")
                LabeledContent("Waiting for the next round-up", value: snap.held == 0 ? "Nothing" : "\(snap.held)")
                    .accessibilityIdentifier("island.roundups.held")
                if snap.recent.isEmpty {
                    Text("No round-ups yet. The first one comes at \(Self.hour(snap.morningHour)).")
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("island.roundups.empty")
                } else {
                    ForEach(snap.recent.prefix(3)) { item in
                        VStack(alignment: .leading, spacing: 2) {
                            Text(item.title).font(.system(.subheadline, design: .rounded).weight(.semibold))
                            Text(item.body).font(.footnote).foregroundStyle(.secondary)
                            Text(item.pushed ? "Sent as a notification" : "Shown in the app")
                                .font(.caption2).foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
    }

    private func autonomyRow(_ r: IslandResident, level: FamiliarAutonomyLevel) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Picker(selection: Binding(get: { level }, set: { new in
                Task { await model.set(new, for: r.id, remote: remote) }
            })) {
                ForEach(FamiliarAutonomyLevel.allCases) { Text($0.title).tag($0) }
            } label: {
                HStack(spacing: 6) {
                    Text(r.name).font(.system(.body, design: .rounded))
                    if model.saving == r.id { ProgressView().controlSize(.mini) }
                }
            }
            .pickerStyle(.menu)
            .accessibilityIdentifier("island.autonomy.\(r.isPip ? "pip" : r.name)")
            Text(level.detail(r.name, pip: pipName))
                .font(.footnote)
                .foregroundStyle(.secondary)
        }
    }
}
