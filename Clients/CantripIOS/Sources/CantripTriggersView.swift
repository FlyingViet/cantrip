import SwiftUI

struct CantripRemoteTrigger: Decodable, Equatable, Identifiable {
    let id: String
    let name: String
    let kind: String
    let kindLabel: String
    let symbol: String
    let enabled: Bool
    let targetKind: String
    let conditionSummary: String
    let cooldownSeconds: Int
    let fireCount: Int
    let lastFiredAt: TimeInterval?
    let lastStatus: String?
}

struct CantripTriggersResponse: Decodable {
    let triggers: [CantripRemoteTrigger]
}

extension CantripRemoteAPI {
    func homeTriggers() async throws -> [CantripRemoteTrigger] {
        let resp: CantripTriggersResponse = try await request(path: "/api/v1/home/triggers", method: "GET")
        return resp.triggers
    }

    func toggleTrigger(id: String, enabled: Bool) async throws {
        struct Ack: Decodable { let ok: Bool? }
        let body = try JSONSerialization.data(withJSONObject: ["enabled": enabled])
        let _: Ack = try await request(path: "/api/v1/home/triggers/\(try Self.pathComponent(id))/toggle", method: "POST", body: body)
    }

    func testTrigger(id: String) async throws {
        struct Ack: Decodable { let ok: Bool? }
        let _: Ack = try await request(path: "/api/v1/home/triggers/\(try Self.pathComponent(id))/test", method: "POST", body: Data("{}".utf8))
    }

    func removeTrigger(id: String) async throws {
        struct Ack: Decodable { let ok: Bool? }
        let _: Ack = try await request(path: "/api/v1/home/triggers/\(try Self.pathComponent(id))", method: "DELETE")
    }
}

/// Scannable Event & Threshold Triggers section (UI Critic HIG: kind badge -> condition -> state ->
/// cooldown/last fired; compact inline Pause/Resume with Test & Remove in overflow).
struct CantripTriggersSectionView: View {
    @ObservedObject var remote: CantripRemoteModel
    var compact: Bool = false

    @State private var triggers: [CantripRemoteTrigger] = []
    @State private var busyID: String?
    @State private var pendingRemove: CantripRemoteTrigger?
    @State private var errorMessage: String?
    @State private var loaded = false

    var body: some View {
        Group {
            if !triggers.isEmpty || errorMessage != nil {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Event Triggers")
                            .font(.subheadline.weight(.semibold))
                        Text("\(triggers.count)")
                            .font(.caption2.weight(.semibold).monospacedDigit())
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(CantripChildTabStyle.neutralFill, in: Capsule())
                        Spacer()
                    }
                    if let errorMessage {
                        HStack(spacing: 6) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.caption)
                                .foregroundStyle(CantripChildTabStyle.work)
                            Text(verbatim: errorMessage)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                    ForEach(triggers) { trigger in
                        triggerRow(trigger)
                    }
                }
                .accessibilityElement(children: .contain)
                .accessibilityIdentifier("autonomy.triggers.section")
                .confirmationDialog(
                    pendingRemove.map { "Remove trigger “\($0.name)”?" } ?? "Remove trigger?",
                    isPresented: Binding(get: { pendingRemove != nil }, set: { if !$0 { pendingRemove = nil } }),
                    titleVisibility: .visible
                ) {
                    if let target = pendingRemove {
                        Button("Remove", role: .destructive) {
                            pendingRemove = nil
                            performAction(target.id) { api in try await api.removeTrigger(id: target.id) }
                        }
                    }
                    Button("Cancel", role: .cancel) { pendingRemove = nil }
                }
            }
        }
        .task(id: remote.isConnected) {
            guard remote.isConnected, !loaded else { return }
            await reload()
        }
    }

    private func triggerRow(_ trigger: CantripRemoteTrigger) -> some View {
        let isBusy = busyID == trigger.id
        return HStack(alignment: .center, spacing: 8) {
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    HStack(spacing: 3) {
                        Image(systemName: trigger.symbol)
                        Text(trigger.kindLabel)
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(CantripChildTabStyle.lane)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(CantripChildTabStyle.lane.opacity(0.14), in: Capsule())

                    Text(verbatim: trigger.name)
                        .font(.subheadline.weight(.semibold))
                        .lineLimit(1)

                    Spacer(minLength: 4)

                    Text(trigger.enabled ? "Armed" : "Paused")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(trigger.enabled ? CantripChildTabStyle.ok : CantripChildTabStyle.work)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background((trigger.enabled ? CantripChildTabStyle.ok : CantripChildTabStyle.work).opacity(0.14), in: Capsule())
                }
                Text(verbatim: trigger.conditionSummary)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                HStack(spacing: 8) {
                    Text("Cooldown \(trigger.cooldownSeconds)s")
                    if trigger.fireCount > 0 { Text("· Fired \(trigger.fireCount)×") }
                    if let last = trigger.lastFiredAt {
                        Text("· \(Date(timeIntervalSince1970: last).formatted(.relative(presentation: .named)))")
                    }
                }
                .font(.caption2)
                .foregroundStyle(.tertiary)
            }
            if isBusy {
                ProgressView().controlSize(.small).frame(width: 44, height: 44)
            } else {
                Button(trigger.enabled ? "Pause" : "Resume") {
                    performAction(trigger.id) { api in try await api.toggleTrigger(id: trigger.id, enabled: !trigger.enabled) }
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.bordered)
                .controlSize(.small)
                .frame(minHeight: 44)

                Menu {
                    Button("Test trigger", systemImage: "bolt.fill") {
                        performAction(trigger.id) { api in try await api.testTrigger(id: trigger.id) }
                    }
                    Divider()
                    Button("Remove…", systemImage: "trash", role: .destructive) {
                        pendingRemove = trigger
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.body)
                        .foregroundStyle(.secondary)
                        .frame(minWidth: 44, minHeight: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("More actions for \(trigger.name)")
            }
        }
        .padding(10)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
    }

    private func reload() async {
        do {
            let result = try await remote.performHistoryRead { try await $0.homeTriggers() }
            triggers = result
            errorMessage = nil
            loaded = true
        } catch CantripRemoteError.http(404, _), CantripRemoteError.http(405, _) {
            errorMessage = nil
        } catch is CancellationError {
            return
        } catch {
            errorMessage = "Could not load triggers: \(error.localizedDescription)"
        }
    }

    private func performAction(_ id: String, _ work: @escaping (CantripRemoteAPI) async throws -> Void) {
        busyID = id
        Task {
            do {
                try await remote.performHistoryRead { api in try await work(api) }
                errorMessage = nil
            } catch {
                errorMessage = "Trigger action failed: \(error.localizedDescription)"
            }
            await reload()
            busyID = nil
        }
    }
}
