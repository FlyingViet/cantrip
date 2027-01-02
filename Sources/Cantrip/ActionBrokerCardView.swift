import SwiftUI

/// Native macOS Spotlight Launcher view for an Approval-Gated Action Broker card.
struct LauncherActionBrokerCardView: View {
    let card: ActionBrokerCard
    @State private var isActing = false
    @State private var confirmingApprove = false
    @State private var showingEditor = false
    @State private var editDraftJSON = ""
    @State private var showingDetails = false
    @State private var errorText: String?

    private var tint: Color {
        switch card.state {
        case .held: return .orange
        case .succeeded: return .green
        case .failed: return .red
        case .cancelled, .expired: return .secondary
        default: return card.kind.isHighRisk ? .orange : .accentColor
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                Image(systemName: card.kind.symbol)
                    .foregroundStyle(tint)
                VStack(alignment: .leading, spacing: 1) {
                    Text(card.explicitHeadline)
                        .font(.callout.weight(.semibold))
                    Text(card.kind.verbTitle + (card.edited == true ? " · Edited (rev \(card.revision))" : ""))
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                Text(card.state.rawValue.capitalized)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(tint)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .background(tint.opacity(0.14), in: Capsule())
            }

            let preview = card.payload.previewLines(kind: card.kind)
            if !preview.isEmpty {
                VStack(alignment: .leading, spacing: 3) {
                    ForEach(Array(preview.enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.caption)
                            .textSelection(.enabled)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
            }

            if card.isOpen, let notice = card.privacyNotice ?? Optional(card.kind.riskLabel) {
                Label(notice, systemImage: card.state == .held ? "exclamationmark.shield.fill" : "shield.lefthalf.filled")
                    .font(.caption2)
                    .foregroundStyle(card.state == .held ? .orange : .secondary)
            }

            if let errorText {
                Text(errorText).font(.caption).foregroundStyle(.red)
            }

            if let note = card.cancelNote {
                Text(note)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            if card.isOpen {
                HStack(spacing: 8) {
                    Button(card.state == .held ? "Approve anyway" : "Approve") {
                        if card.kind.requiresExplicitConfirm || card.state == .held {
                            confirmingApprove = true
                        } else {
                            approveNow()
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(isActing)

                    if card.kind != .gatesTrust && card.kind != .clusterShare { Button("Edit") {
                        if let data = try? JSONEncoder().encode(card.payload),
                           let obj = try? JSONSerialization.jsonObject(with: data),
                           let pretty = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
                            editDraftJSON = String(decoding: pretty, as: UTF8.self)
                        } else {
                            editDraftJSON = "{}"
                        }
                        showingEditor = true
                    }
                    .buttonStyle(.bordered)
                    .disabled(isActing) }

                    Button("Cancel", role: .cancel) {
                        isActing = true
                        _ = try? ActionBroker.shared.cancel(id: card.id, actor: "mac_panel")
                        isActing = false
                    }
                    .buttonStyle(.bordered)
                    .disabled(isActing)
                }
            } else {
                HStack(spacing: 6) {
                    Text(card.statusLine)
                        .font(.caption)
                        .foregroundStyle(card.state == .failed ? .red : .secondary)
                    Spacer()
                    Button(showingDetails ? "Hide details" : "View details") {
                        showingDetails.toggle()
                    }
                    .font(.caption2)
                    .buttonStyle(.borderless)
                }
                if showingDetails {
                    VStack(alignment: .leading, spacing: 2) {
                        if let ex = card.executor { Text("Approved via: \(ex)").font(.caption2).foregroundStyle(.secondary) }
                        if let ref = card.resultReference { Text("Reference: \(ref)").font(.caption2).foregroundStyle(.secondary) }
                        Text("Digest: \(String(card.payloadDigest.prefix(16)))… (rev \(card.revision))")
                            .font(.caption2.monospaced()).foregroundStyle(.tertiary)
                    }
                }
            }
        }
        .padding(10)
        .background(Color.primary.opacity(0.04), in: RoundedRectangle(cornerRadius: 10))
        .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(tint.opacity(0.3), lineWidth: 1))
        .confirmationDialog("Confirm: \(card.explicitHeadline)?", isPresented: $confirmingApprove) {
            Button(card.kind.verbTitle, role: card.kind.isHighRisk ? .destructive : nil) { approveNow() }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(card.privacyNotice ?? card.kind.riskLabel)
        }
        .popover(isPresented: $showingEditor) {
            VStack(alignment: .leading, spacing: 8) {
                Text("Edit \(card.kind.verbTitle)").font(.headline)
                if let errorText {
                    Text(errorText).font(.caption).foregroundStyle(.red)
                }
                TextEditor(text: $editDraftJSON)
                    .font(.system(.caption, design: .monospaced))
                    .frame(width: 360, height: 180)
                    .padding(4)
                    .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 6))
                HStack {
                    Spacer()
                    Button("Cancel") { showingEditor = false }
                    Button("Save") {
                        do {
                            let decoded = try JSONDecoder().decode(ActionBrokerPayload.self, from: Data(editDraftJSON.utf8))
                            _ = try ActionBroker.shared.edit(id: card.id, newPayload: decoded)
                            errorText = nil
                            showingEditor = false
                        } catch {
                            errorText = error.localizedDescription
                        }
                    }
                    .buttonStyle(.borderedProminent)
                }
            }
            .padding(12)
        }
    }

    private func approveNow() {
        errorText = nil
        isActing = true
        Task {
            do {
                _ = try await ActionBroker.shared.approve(
                    id: card.id,
                    revision: card.revision,
                    payloadDigest: card.payloadDigest,
                    approvalNonce: card.approvalNonce,
                    gesture: "mac_panel",
                    executorLabel: "Mac Launcher"
                )
            } catch {
                errorText = error.localizedDescription
            }
            isActing = false
        }
    }
}
