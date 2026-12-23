import SwiftUI

/// Remote wire model for an Approval-Gated Action Broker card (shared across iOS/Duo, Familiar, and the Mac's Home window).
struct CantripRemoteActionCard: Decodable, Equatable, Identifiable {
    let id: String
    let kind: String
    let symbol: String
    let verbTitle: String
    let title: String
    let headline: String
    let targetSummary: String
    let previewLines: [String]
    let revision: Int
    let payloadDigest: String
    let approvalNonce: String?
    let state: String
    let isHighRisk: Bool
    let riskLabel: String
    let requiresConfirm: Bool
    let statusLine: String
    let expiresAt: TimeInterval
    let updatedAt: TimeInterval
    let actions: [String]
    let privacyNotice: String?
    let findings: [String]?
    let detail: String?
    let resultReference: String?
    let executor: String?
    let edited: Bool?
    let payload: EditablePayload?
    /// What came of asking on the Mac, while the card is open.
    var confirmation: String? = nil
    var confirming: Bool? = nil
    var createdAt: TimeInterval? = nil
    /// What Cancel means where it does more than leave this card unrun.
    var cancelNote: String? = nil
    /// The tab that raised it (`GET /api/v1/actions/open`).
    var originSessionID: String? = nil
    var originTitle: String? = nil

    struct EditablePayload: Codable, Equatable {
        var to: [String]?
        var cc: [String]?
        var bcc: [String]?
        var subject: String?
        var body: String?
        var recipient: String?
        var calendar: String?
        var list: String?
        var title: String?
        var startISO: String?
        var endISO: String?
        var timeZone: String?
        var attendees: [String]?
        var dueISO: String?
        var notes: String?
        var serviceID: String?
        var scriptID: String?
        var args: [String: String]?
        var reason: String?
    }

    var isOpen: Bool { state == "pending" || state == "held" }
}

/// Interactive Approval-Gated Action Broker card following UI Critic HIG:
/// type icon + explicit irreversible verb headline -> target/preview -> Privacy Gate/risk strip
/// -> primary Approve / secondary Edit / tertiary Cancel, replaced in-place by execution receipt.
struct CantripActionBrokerCardView: View {
    let card: CantripRemoteActionCard
    @ObservedObject var remote: CantripRemoteModel

    @State private var isActing = false
    @State private var confirmingApprove = false
    @State private var showingEditor = false
    @State private var showingReceiptDetails = false
    @State private var errorText: String?
    @State private var canSetUp = false
    @State private var canAskMac = false

    private var accentColor: Color {
        switch card.state {
        case "held": return CantripChildTabStyle.work
        case "succeeded": return CantripChildTabStyle.ok
        case "failed": return CantripChildTabStyle.bad
        case "cancelled", "expired": return .secondary
        default: return card.isHighRisk ? CantripChildTabStyle.work : .accentColor
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            // Header: type icon + explicit irreversible verb & full target (never truncated mid-target).
            HStack(alignment: .top, spacing: 10) {
                Image(systemName: card.symbol)
                    .font(.body.weight(.semibold))
                    .foregroundStyle(accentColor)
                    .frame(width: 28, height: 28)
                    .background(accentColor.opacity(0.14), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityHidden(true)
                VStack(alignment: .leading, spacing: 2) {
                    Text(verbatim: card.headline)
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    HStack(spacing: 6) {
                        Text(card.verbTitle)
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                        if card.edited == true {
                            Text("· Edited (rev \(card.revision))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                Spacer(minLength: 4)
                stateBadge
            }

            // Preview payload lines
            if !card.previewLines.isEmpty {
                VStack(alignment: .leading, spacing: 4) {
                    ForEach(Array(card.previewLines.enumerated()), id: \.offset) { _, line in
                        Text(verbatim: line)
                            .font(.caption)
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 10))
            }

            // Risk & Privacy Gate strip
            if card.isOpen {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: card.state == "held" ? "exclamationmark.shield.fill" : "shield.lefthalf.filled")
                        .font(.caption)
                        .foregroundStyle(card.state == "held" ? CantripChildTabStyle.work : .secondary)
                    Text(verbatim: card.privacyNotice ?? card.riskLabel)
                        .font(.caption)
                        .foregroundStyle(card.state == "held" ? CantripChildTabStyle.work : .secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }

            if let message = errorText ?? card.confirmation, card.isOpen || errorText != nil {
                VStack(alignment: .leading, spacing: 8) {
                    Text(verbatim: message)
                        .font(.caption)
                        .foregroundStyle(errorText == nil ? Color.secondary : CantripChildTabStyle.bad)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("action.broker.message.\(card.id)")
                    if card.isOpen, canSetUp {
                        Button("Use This Device to Approve") { run { await remote.setUpToApprove() } }
                            .accessibilityIdentifier("action.broker.setup.\(card.id)")
                    }
                    if card.isOpen, canAskMac {
                        Button("Ask on the Mac Instead") { run { await remote.askOnMac(card) } }
                            .accessibilityIdentifier("action.broker.askmac.\(card.id)")
                    }
                }
                .font(.subheadline.weight(.semibold))
                .buttonStyle(.bordered)
                .disabled(isActing || !remote.isConnected)
            }

            // Actions (open) OR in-place Receipt (terminal)
            if card.isOpen {
                if let note = card.cancelNote {
                    Text(verbatim: note)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .accessibilityIdentifier("action.broker.cancelnote.\(card.id)")
                }
                HStack(spacing: 8) {
                    Button {
                        if card.requiresConfirm || card.state == "held" {
                            confirmingApprove = true
                        } else {
                            performApprove()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            if isActing { ProgressView().controlSize(.small) }
                            else { Image(systemName: "checkmark.circle.fill") }
                            Text(card.state == "held" ? "Approve anyway" : "Approve")
                                .lineLimit(1)
                        }
                        .font(.subheadline.weight(.semibold))
                        .frame(minHeight: 44)
                        .frame(maxWidth: .infinity)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(card.state == "held" ? CantripChildTabStyle.work : .accentColor)
                    .disabled(isActing || !remote.isConnected)
                    .accessibilityIdentifier("action.broker.approve.\(card.id)")

                    if card.actions.contains("edit") {
                        Button {
                            showingEditor = true
                        } label: {
                            Text("Edit")
                                .font(.subheadline.weight(.semibold))
                                .frame(minWidth: 56, minHeight: 44)
                        }
                        .buttonStyle(.bordered)
                        .disabled(isActing || !remote.isConnected)
                        .accessibilityIdentifier("action.broker.edit.\(card.id)")
                    }

                    Button(role: .cancel) {
                        performCancel()
                    } label: {
                        Text("Cancel")
                            .font(.subheadline)
                            .frame(minWidth: 64, minHeight: 44)
                    }
                    .buttonStyle(.borderless)
                    .foregroundStyle(.secondary)
                    .disabled(isActing || !remote.isConnected)
                    .accessibilityIdentifier("action.broker.cancel.\(card.id)")
                }
            } else {
                receiptView
            }
        }
        .padding(12)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 14))
        .overlay(
            RoundedRectangle(cornerRadius: 14)
                .strokeBorder(accentColor.opacity(card.isOpen ? 0.35 : 0.18), lineWidth: 1)
        )
        .confirmationDialog(
            "Confirm: \(card.headline)?",
            isPresented: $confirmingApprove,
            titleVisibility: .visible
        ) {
            Button(card.verbTitle, role: card.isHighRisk ? .destructive : nil) {
                performApprove()
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text(card.privacyNotice ?? card.riskLabel)
        }
        .sheet(isPresented: $showingEditor) {
            CantripActionBrokerEditSheet(card: card) { updatedPayload in
                let ok = await remote.editActionCard(id: card.id, payload: updatedPayload)
                if !ok { errorText = remote.errorMessage ?? "Could not save edits." }
                return ok
            }
        }
    }

    private var stateBadge: some View {
        Text(card.state.capitalized)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(accentColor)
            .padding(.horizontal, 7)
            .padding(.vertical, 3)
            .background(accentColor.opacity(0.14), in: Capsule())
    }

    private var receiptView: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: card.state == "succeeded" ? "checkmark.seal.fill"
                      : card.state == "failed" ? "xmark.octagon.fill" : "minus.circle")
                    .foregroundStyle(accentColor)
                Text(verbatim: card.statusLine)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(card.state == "failed" ? CantripChildTabStyle.bad : .secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 4)
                Button(showingReceiptDetails ? "Hide details" : "View details") {
                    showingReceiptDetails.toggle()
                }
                .font(.caption.weight(.semibold))
                .buttonStyle(.borderless)
            }
            if showingReceiptDetails {
                VStack(alignment: .leading, spacing: 3) {
                    if let executor = card.executor {
                        Text("Approved via: \(executor)").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text("Target: \(card.targetSummary)").font(.caption2).foregroundStyle(.secondary)
                    if let ref = card.resultReference {
                        Text("Reference: \(ref)").font(.caption2).foregroundStyle(.secondary)
                    }
                    Text("Updated: \(Date(timeIntervalSince1970: card.updatedAt).formatted(date: .abbreviated, time: .shortened))")
                        .font(.caption2).foregroundStyle(.secondary)
                    Text("Digest: \(String(card.payloadDigest.prefix(16)))… (rev \(card.revision))")
                        .font(.caption2.monospaced()).foregroundStyle(.tertiary)
                }
                .padding(.top, 2)
            }
        }
    }

    private func performApprove() { run { await remote.approveActionCard(card) } }

    private func run(_ work: @escaping () async -> CantripActionCardOutcome) {
        (errorText, canSetUp, canAskMac) = (nil, false, false)
        isActing = true
        Task {
            if case .notApproved(let why, let setUp, let askMac) = await work() { (errorText, canSetUp, canAskMac) = (why, setUp, askMac) }
            isActing = false
        }
    }

    private func performCancel() {
        errorText = nil
        isActing = true
        Task {
            let ok = await remote.cancelActionCard(id: card.id)
            isActing = false
            if !ok { errorText = remote.errorMessage ?? "Could not cancel action." }
        }
    }
}

private struct CantripActionBrokerEditSheet: View {
    let card: CantripRemoteActionCard
    let onSave: (CantripRemoteActionCard.EditablePayload) async -> Bool
    @Environment(\.dismiss) private var dismiss

    @State private var toText: String
    @State private var ccText: String
    @State private var bccText: String
    @State private var subjectText: String
    @State private var bodyText: String
    @State private var recipientText: String
    @State private var titleText: String
    @State private var calendarText: String
    @State private var startISOText: String
    @State private var endISOText: String
    @State private var timeZoneText: String
    @State private var attendeesText: String
    @State private var listText: String
    @State private var dueISOText: String
    @State private var notesText: String
    @State private var reasonText: String
    @State private var isSaving = false
    @State private var saveError: String?

    init(card: CantripRemoteActionCard, onSave: @escaping (CantripRemoteActionCard.EditablePayload) async -> Bool) {
        self.card = card
        self.onSave = onSave
        _toText = State(initialValue: (card.payload?.to ?? []).joined(separator: ", "))
        _ccText = State(initialValue: (card.payload?.cc ?? []).joined(separator: ", "))
        _bccText = State(initialValue: (card.payload?.bcc ?? []).joined(separator: ", "))
        _subjectText = State(initialValue: card.payload?.subject ?? "")
        _bodyText = State(initialValue: card.payload?.body ?? "")
        _recipientText = State(initialValue: card.payload?.recipient ?? "")
        _titleText = State(initialValue: card.payload?.title ?? "")
        _calendarText = State(initialValue: card.payload?.calendar ?? "")
        _startISOText = State(initialValue: card.payload?.startISO ?? "")
        _endISOText = State(initialValue: card.payload?.endISO ?? "")
        _timeZoneText = State(initialValue: card.payload?.timeZone ?? "")
        _attendeesText = State(initialValue: (card.payload?.attendees ?? []).joined(separator: ", "))
        _listText = State(initialValue: card.payload?.list ?? "")
        _dueISOText = State(initialValue: card.payload?.dueISO ?? "")
        _notesText = State(initialValue: card.payload?.notes ?? "")
        _reasonText = State(initialValue: card.payload?.reason ?? "")
    }

    var body: some View {
        NavigationStack {
            Form {
                if let saveError {
                    Section {
                        Text(verbatim: saveError)
                            .font(.caption)
                            .foregroundStyle(CantripChildTabStyle.bad)
                    }
                }
                if card.kind == "mail_draft" || card.kind == "mail_send" {
                    Section("Email") {
                        TextField("To (comma-separated)", text: $toText)
                        TextField("CC (optional)", text: $ccText)
                        TextField("BCC (optional)", text: $bccText)
                        TextField("Subject", text: $subjectText)
                        TextEditor(text: $bodyText).frame(minHeight: 120)
                    }
                } else if card.kind == "message_send" {
                    Section("Message") {
                        TextField("Recipient", text: $recipientText)
                        TextEditor(text: $bodyText).frame(minHeight: 120)
                    }
                } else if card.kind == "calendar_create" {
                    Section("Calendar Event") {
                        TextField("Title", text: $titleText)
                        TextField("Calendar", text: $calendarText)
                        TextField("Start (ISO-8601)", text: $startISOText)
                        TextField("End (ISO-8601)", text: $endISOText)
                        TextField("Time Zone", text: $timeZoneText)
                        TextField("Attendees (comma-separated)", text: $attendeesText)
                        TextEditor(text: $notesText).frame(minHeight: 90)
                    }
                } else if card.kind == "reminder_create" {
                    Section("Reminder") {
                        TextField("Title", text: $titleText)
                        TextField("List", text: $listText)
                        TextField("Due (ISO-8601)", text: $dueISOText)
                        TextEditor(text: $notesText).frame(minHeight: 90)
                    }
                } else {
                    Section("Execution Note") {
                        Text("Target: \(card.targetSummary)").foregroundStyle(.secondary)
                        TextField("Reason", text: $reasonText)
                    }
                }
            }
            .navigationTitle("Edit Action")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }.disabled(isSaving)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        isSaving = true
                        var updated = card.payload ?? CantripRemoteActionCard.EditablePayload()
                        let splitCSV: (String) -> [String]? = { raw in
                            let items = raw.split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
                            return items.isEmpty ? nil : items
                        }
                        if card.kind == "mail_draft" || card.kind == "mail_send" {
                            updated.to = splitCSV(toText)
                            updated.cc = splitCSV(ccText)
                            updated.bcc = splitCSV(bccText)
                            updated.subject = subjectText
                            updated.body = bodyText
                        } else if card.kind == "message_send" {
                            updated.recipient = recipientText
                            updated.body = bodyText
                        } else if card.kind == "calendar_create" {
                            updated.title = titleText
                            updated.calendar = calendarText
                            updated.startISO = startISOText
                            updated.endISO = endISOText
                            updated.timeZone = timeZoneText
                            updated.attendees = splitCSV(attendeesText)
                            updated.notes = notesText
                        } else if card.kind == "reminder_create" {
                            updated.title = titleText
                            updated.list = listText
                            updated.dueISO = dueISOText
                            updated.notes = notesText
                        } else {
                            updated.reason = reasonText
                        }
                        saveError = nil
                        Task {
                            let ok = await onSave(updated)
                            isSaving = false
                            if ok { dismiss() }
                            else { saveError = "Could not save edits. Check the fields and try again." }
                        }
                    }
                    .disabled(isSaving)
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 440, minHeight: 340)
        #endif
    }
}
