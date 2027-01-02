import CryptoKit
import Darwin
import Foundation
import SystemConfiguration

// MARK: - Approval-Gated Action Broker (Separate Security Domain)

/// Strictly allowlisted typed local write adapters. Arbitrary shell commands are never accepted.
enum ActionBrokerKind: String, Codable, CaseIterable, Equatable, Sendable {
    case mailDraft = "mail_draft"
    case mailSend = "mail_send"
    case messageSend = "message_send"
    case calendarCreate = "calendar_create"
    case reminderCreate = "reminder_create"
    case serviceRestart = "service_restart"
    case safeScript = "safe_script"
    /// A changed `.cantrip/gates.json` on a merge's target branch, or a child tab's change to a file
    /// its merge check depends on (`ProtectedFileApproval`). Only the host raises it
    /// (`GatesApprovalCards`); nothing an agent can call proposes, edits or cancels one.
    case gatesTrust = "gates_trust"
    /// Pending signed cluster-bundle or signed-setting changes (`ClusterSettings.share()`).
    /// Only the coordinator host raises it (`ClusterShareApprovalCards`), and approval requires
    /// verified owner biometric confirmation (Touch ID/Mac password or Face ID + App Attest).
    case clusterShare = "cluster_share"

    var verbTitle: String {
        switch self {
        case .mailDraft: return "Create mail draft"
        case .mailSend: return "Send email"
        case .messageSend: return "Send message"
        case .calendarCreate: return "Create calendar event"
        case .reminderCreate: return "Create reminder"
        case .serviceRestart: return "Restart service"
        case .safeScript: return "Run safe script"
        case .gatesTrust: return "Approve merge checks"
        case .clusterShare: return "Share cluster settings"
        }
    }

    var symbol: String {
        switch self {
        case .mailDraft: return "envelope.badge"
        case .mailSend: return "paperplane.fill"
        case .messageSend: return "message.fill"
        case .calendarCreate: return "calendar.badge.plus"
        case .reminderCreate: return "checklist"
        case .serviceRestart: return "arrow.clockwise.circle.fill"
        case .safeScript: return "terminal.fill"
        case .gatesTrust: return "checkmark.shield.fill"
        case .clusterShare: return "person.2.badge.key.fill"
        }
    }

    var isHighRisk: Bool {
        switch self {
        case .mailSend, .messageSend, .serviceRestart, .safeScript, .gatesTrust, .clusterShare: return true
        case .mailDraft, .calendarCreate, .reminderCreate: return false
        }
    }

    var riskLabel: String {
        switch self {
        case .mailSend: return "Sends email externally"
        case .messageSend: return "Sends message externally"
        case .serviceRestart: return "Restarts local service"
        case .safeScript: return "Runs allowlisted local script"
        case .gatesTrust: return "These commands run on this Mac before child tabs merge"
        case .clusterShare: return "Signs and pushes shared settings to every device in your cluster"
        case .calendarCreate: return "Modifies Calendar (invites send externally)"
        case .reminderCreate: return "Adds Reminder on this Mac"
        case .mailDraft: return "Creates unsent Mail draft"
        }
    }

    var requiresExplicitConfirm: Bool {
        switch self {
        case .mailSend, .messageSend, .serviceRestart, .safeScript, .gatesTrust, .clusterShare: return true
        case .mailDraft, .calendarCreate, .reminderCreate: return false
        }
    }
}

enum ActionBrokerState: String, Codable, Equatable, Sendable {
    case pending
    case held
    case approved
    case executing
    case succeeded
    case failed
    case cancelled
    case expired

    var isOpen: Bool { self == .pending || self == .held }
}

struct ActionBrokerPayload: Codable, Equatable, Sendable {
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

    /// Returns a normalized copy trimming whitespace and deduplicating recipient arrays.
    func normalized() -> ActionBrokerPayload {
        func clean(_ s: String?) -> String? {
            guard let t = s?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty else { return nil }
            return t
        }
        func cleanList(_ items: [String]?) -> [String]? {
            guard let items else { return nil }
            var seen = Set<String>()
            let cleaned = items.compactMap(clean).filter { seen.insert($0.lowercased()).inserted }
            return cleaned.isEmpty ? nil : cleaned
        }
        var copy = ActionBrokerPayload()
        copy.to = cleanList(to)
        copy.cc = cleanList(cc)
        copy.bcc = cleanList(bcc)
        copy.subject = clean(subject)
        copy.body = clean(body)
        copy.recipient = clean(recipient)
        copy.calendar = clean(calendar)
        copy.list = clean(list)
        copy.title = clean(title)
        copy.startISO = clean(startISO)
        copy.endISO = clean(endISO)
        copy.timeZone = clean(timeZone)
        copy.attendees = cleanList(attendees)
        copy.dueISO = clean(dueISO)
        copy.notes = clean(notes)
        copy.serviceID = clean(serviceID)
        copy.scriptID = clean(scriptID)
        if let args, !args.isEmpty {
            var cleanedArgs: [String: String] = [:]
            for (k, v) in args {
                let ck = k.trimmingCharacters(in: .whitespacesAndNewlines)
                if !ck.isEmpty { cleanedArgs[ck] = v }
            }
            copy.args = cleanedArgs.isEmpty ? nil : cleanedArgs
        }
        copy.reason = clean(reason)
        return copy
    }

    /// Deterministic length-prefixed SHA-256 digest binding domain, actionID, revision, kind,
    /// resolved execution manifest (for service/script actions), and every payload field.
    func canonicalDigest(
        actionID: UUID,
        revision: Int,
        kind: ActionBrokerKind,
        manifest: ActionBrokerResolvedManifest? = nil
    ) -> String {
        var hasher = SHA256()
        func feed(_ tag: String, _ value: String) {
            let t = Array(tag.utf8)
            let v = Array(value.utf8)
            var tLen = UInt32(t.count).bigEndian
            var vLen = UInt32(v.count).bigEndian
            withUnsafeBytes(of: &tLen) { hasher.update(bufferPointer: $0) }
            hasher.update(data: t)
            withUnsafeBytes(of: &vLen) { hasher.update(bufferPointer: $0) }
            hasher.update(data: v)
        }
        func feedList(_ tag: String, _ list: [String]?) {
            guard let list else { return }
            feed("\(tag).count", String(list.count))
            for (idx, item) in list.enumerated() { feed("\(tag)[\(idx)]", item) }
        }
        feed("domain", "cantrip.action-broker.v1")
        feed("actionID", actionID.uuidString)
        feed("revision", String(revision))
        feed("kind", kind.rawValue)
        if let manifest {
            if let d = manifest.serviceDriver { feed("manifest.driver", d) }
            if let t = manifest.serviceTarget { feed("manifest.target", t) }
            if let p = manifest.scriptPath { feed("manifest.scriptPath", p) }
            if let h = manifest.scriptSHA256 { feed("manifest.scriptSHA256", h) }
            if let w = manifest.workingDirectory { feed("manifest.workdir", w) }
            feedList("manifest.allowedArgs", manifest.allowedArgKeys)
            if let to = manifest.timeoutSeconds { feed("manifest.timeout", String(to)) }
        }
        feedList("to", to)
        feedList("cc", cc)
        feedList("bcc", bcc)
        if let subject { feed("subject", subject) }
        if let body { feed("body", body) }
        if let recipient { feed("recipient", recipient) }
        if let calendar { feed("calendar", calendar) }
        if let list { feed("list", list) }
        if let title { feed("title", title) }
        if let startISO { feed("startISO", startISO) }
        if let endISO { feed("endISO", endISO) }
        if let timeZone { feed("timeZone", timeZone) }
        feedList("attendees", attendees)
        if let dueISO { feed("dueISO", dueISO) }
        if let notes { feed("notes", notes) }
        if let serviceID { feed("serviceID", serviceID) }
        if let scriptID { feed("scriptID", scriptID) }
        if let args {
            for key in args.keys.sorted() {
                feed("arg.\(key)", args[key] ?? "")
            }
        }
        if let reason { feed("reason", reason) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// Outbound text that leaves the device and must be scanned by Privacy Gate before approval.
    func outboundTextForPrivacyScan(kind: ActionBrokerKind) -> String? {
        switch kind {
        case .mailSend:
            return [subject, body].compactMap { $0 }.joined(separator: "\n")
        case .messageSend:
            return body
        case .calendarCreate where !(attendees ?? []).isEmpty:
            return [title, notes].compactMap { $0 }.joined(separator: "\n")
        default:
            return nil
        }
    }

    func targetSummary(kind: ActionBrokerKind) -> String {
        switch kind {
        case .mailDraft, .mailSend:
            let recipients = (to ?? []).joined(separator: ", ")
            return recipients.isEmpty ? (subject ?? "Email") : recipients
        case .messageSend:
            return recipient ?? "Recipient"
        case .calendarCreate:
            let cal = calendar.map { " (\($0))" } ?? ""
            return (title ?? "Calendar event") + cal
        case .reminderCreate:
            let lst = list.map { " (\($0))" } ?? ""
            return (title ?? "Reminder") + lst
        case .serviceRestart:
            return serviceID ?? "Service"
        case .safeScript:
            return scriptID ?? "Script"
        case .gatesTrust:
            return title ?? "a repository"
        case .clusterShare:
            return title ?? "cluster settings"
        }
    }

    func previewLines(kind: ActionBrokerKind) -> [String] {
        var lines: [String] = []
        switch kind {
        case .mailDraft, .mailSend:
            if let to, !to.isEmpty { lines.append("To: \(to.joined(separator: ", "))") }
            if let cc, !cc.isEmpty { lines.append("CC: \(cc.joined(separator: ", "))") }
            if let bcc, !bcc.isEmpty { lines.append("BCC: \(bcc.joined(separator: ", "))") }
            if let subject { lines.append("Subject: \(subject)") }
            if let body { lines.append(body) }
        case .messageSend:
            if let recipient { lines.append("To: \(recipient)") }
            if let body { lines.append(body) }
        case .calendarCreate:
            if let title { lines.append("Event: \(title)") }
            if let startISO {
                let range = endISO.map { "\(startISO) → \($0)" } ?? startISO
                lines.append("When: \(range)" + (timeZone.map { " (\($0))" } ?? ""))
            }
            if let calendar { lines.append("Calendar: \(calendar)") }
            if let attendees, !attendees.isEmpty { lines.append("Attendees (external): \(attendees.joined(separator: ", "))") }
            if let notes { lines.append("Notes: \(notes)") }
        case .reminderCreate:
            if let title { lines.append("Reminder: \(title)") }
            if let list { lines.append("List: \(list)") }
            if let dueISO { lines.append("Due: \(dueISO)") }
            if let notes { lines.append("Notes: \(notes)") }
        case .serviceRestart:
            if let serviceID { lines.append("Service ID: \(serviceID)") }
            if let reason { lines.append("Reason: \(reason)") }
        case .safeScript:
            if let scriptID { lines.append("Script ID: \(scriptID)") }
            if let args, !args.isEmpty {
                let pairs = args.keys.sorted().map { "\($0)=\(args[$0] ?? "")" }.joined(separator: ", ")
                lines.append("Arguments: \(pairs)")
            }
            if let reason { lines.append("Reason: \(reason)") }
        case .gatesTrust, .clusterShare:
            if let subject { lines.append(subject) }
            if let body { lines.append(body) }
        }
        return lines
    }
}

/// Immutable execution target snapshot resolved at proposal/edit time and bound into `payloadDigest`
/// so config edits between proposal and approval cannot retarget a service or script.
struct ActionBrokerResolvedManifest: Codable, Equatable, Sendable {
    var serviceDriver: String?
    var serviceTarget: String?
    var scriptPath: String?
    var scriptSHA256: String?
    var workingDirectory: String?
    var allowedArgKeys: [String]?
    var timeoutSeconds: Int?
}

struct ActionBrokerProposal: Decodable, Equatable {
    let kind: ActionBrokerKind
    let title: String?
    let payload: ActionBrokerPayload
    let expiresInMinutes: Int?
}

struct ActionBrokerCard: Codable, Equatable, Identifiable, Sendable {
    var id: UUID
    var kind: ActionBrokerKind
    var title: String
    var targetSummary: String
    var payload: ActionBrokerPayload
    var resolvedManifest: ActionBrokerResolvedManifest?
    var revision: Int
    var payloadDigest: String
    /// Single-use per-revision 256-bit host-minted nonce required to confirm approval.
    var approvalNonce: String
    var idempotencyKey: String
    var state: ActionBrokerState
    var findings: [String]?
    var detail: String?
    var resultReference: String?
    var executor: String?
    var originSessionID: UUID?
    /// Raised in a private tab, or its tab was made private while it waited. Kept on the card: the tab may close first.
    var fromPrivateTab: Bool? = nil
    var messageID: UUID?
    var edited: Bool?
    /// Until when this Mac asks its owner to confirm; once past, nobody did.
    var confirmUntil: Date?
    var createdAt: Date
    var expiresAt: Date
    var updatedAt: Date

    var isOpen: Bool { state.isOpen }

    var explicitHeadline: String {
        switch kind {
        case .mailSend: return "Send email to \(targetSummary)"
        case .mailDraft: return "Draft email to \(targetSummary)"
        case .messageSend: return "Send message to \(targetSummary)"
        case .calendarCreate: return "Create event: \(targetSummary)"
        case .reminderCreate: return "Add reminder: \(targetSummary)"
        case .serviceRestart: return "Restart \(targetSummary)"
        case .safeScript: return "Run script: \(targetSummary)"
        case .gatesTrust:
            return payload.args?["path"].map { "Approve the changed \($0) for \(targetSummary)" } ?? "Approve the new merge checks for \(targetSummary)"
        case .clusterShare:
            return "Share updated \(targetSummary) with all devices"
        }
    }

    var privacyNotice: String? {
        if state == .held, let findings, !findings.isEmpty {
            return "Privacy Gate flagged: \(findings.joined(separator: ", ")). Review or edit before approving."
        }
        if kind == .mailSend || kind == .messageSend {
            return "Sends content externally to \(targetSummary)."
        }
        if kind == .calendarCreate, !(payload.attendees ?? []).isEmpty {
            return "Sends calendar invites to \((payload.attendees ?? []).joined(separator: ", "))."
        }
        return nil
    }

    /// What Cancel means where it does more than leave this card unrun.
    var cancelNote: String? {
        guard isOpen else { return nil }
        if kind == .clusterShare {
            return "If you cancel, Cantrip won't ask again for this exact change. You can still share it later in Settings › Devices."
        }
        guard kind == .gatesTrust else { return nil }
        if payload.args?["path"] != nil { return "If you cancel, the child tab doesn't land with this change. Try Again on the child tab asks again." }
        return "If you cancel, Cantrip won't ask again about this version, and merges that need it keep waiting. "
            + "You can still approve it later with \"cantrip gates trust\" in a terminal."
    }

    /// What a phone signs as the content it showed.
    var shown: [String] { [explicitHeadline, kind.riskLabel] + payload.previewLines(kind: kind) }

    /// What came of asking on this Mac, while the card is still open.
    var confirmation: String? {
        guard isOpen, let confirmUntil else { return nil }
        let mac = SCDynamicStoreCopyComputerName(nil, nil) as String? ?? "the Mac"
        return confirmUntil > Date() ? "Waiting for you to confirm on \(mac). It asks for 90 seconds." : "Not confirmed on \(mac), so nothing ran."
    }

    var statusLine: String {
        switch state {
        case .pending: return "Waiting for your approval. Nothing runs until you tap Approve."
        case .held: return privacyNotice ?? "Held by Privacy Gate. Review or edit before approving."
        case .approved, .executing: return "Approved. Executing \(kind.verbTitle.lowercased())…"
        case .succeeded: return detail ?? "Completed."
        case .failed: return "Failed: \(detail ?? "Adapter error")."
        case .cancelled: return detail ?? "Cancelled. Nothing was executed."
        case .expired: return "Expired before approval. Nothing was executed."
        }
    }

    var snapshot: [String: Any] {
        snapshot(includeApprovalNonce: true)
    }

    func snapshot(includeApprovalNonce: Bool) -> [String: Any] {
        var obj: [String: Any] = [
            "id": id.uuidString,
            "kind": kind.rawValue,
            "symbol": kind.symbol,
            "verbTitle": kind.verbTitle,
            "title": title,
            "headline": explicitHeadline,
            "targetSummary": targetSummary,
            "previewLines": payload.previewLines(kind: kind),
            "revision": revision,
            "payloadDigest": payloadDigest,
            "state": state.rawValue,
            "isHighRisk": kind.isHighRisk || !(payload.attendees ?? []).isEmpty,
            "riskLabel": kind.riskLabel,
            "requiresConfirm": kind.requiresExplicitConfirm,
            "statusLine": statusLine,
            "expiresAt": expiresAt.timeIntervalSince1970,
            "createdAt": createdAt.timeIntervalSince1970,
            "updatedAt": updatedAt.timeIntervalSince1970,
            "actions": isOpen ? ((kind == .gatesTrust || kind == .clusterShare) ? ["approve", "cancel"] : ["approve", "edit", "cancel"]) : [String](),
        ]
        if includeApprovalNonce && isOpen {
            obj["approvalNonce"] = approvalNonce
        }
        if let privacyNotice { obj["privacyNotice"] = privacyNotice }
        if let cancelNote { obj["cancelNote"] = cancelNote }
        if let findings, !findings.isEmpty { obj["findings"] = findings }
        if let detail { obj["detail"] = detail }
        if let resultReference { obj["resultReference"] = resultReference }
        if let executor { obj["executor"] = executor }
        if let edited { obj["edited"] = edited }
        if let confirmation {
            obj["confirmation"] = confirmation
            obj["confirming"] = (confirmUntil ?? .distantPast) > Date()
        }
        if let data = try? JSONEncoder().encode(payload),
           let dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            obj["payload"] = dict
        }
        return obj
    }

    var fallbackText: String {
        let preview = payload.previewLines(kind: kind).map { "> \($0)" }.joined(separator: "\n")
        var lines = ["**\(explicitHeadline)**", "", preview, "", statusLine]
        if isOpen { lines.append("Approve, edit, or cancel from the action card in Cantrip.") }
        return lines.joined(separator: "\n")
    }
}

// MARK: - Local Operator Allowlist Configuration

struct ActionBrokerConfig: Codable, Equatable, Sendable {
    struct ServiceEntry: Codable, Equatable, Sendable {
        /// "docker" or "launchd"
        var driver: String
        /// Concrete container name or launchd service target (e.g. "gui/501/com.example.worker").
        var target: String
        var displayName: String?
    }

    struct SafeScriptEntry: Codable, Equatable, Sendable {
        /// Absolute path inside `scriptsRoot` (or absolute path pinned by exact SHA-256).
        var path: String
        /// Required lowercase hex SHA-256 digest of the executable script bytes.
        var sha256: String
        var workingDirectory: String
        var allowedArgKeys: [String]
        var timeoutSeconds: Int?
        var displayName: String?
    }

    var services: [String: ServiceEntry] = [:]
    var scripts: [String: SafeScriptEntry] = [:]

    static func defaultURL() -> URL {
        CantripPaths.cache
            .appendingPathComponent("action-broker", isDirectory: true)
            .appendingPathComponent("config.json")
    }

    static func load(from url: URL = defaultURL()) -> ActionBrokerConfig {
        guard let data = try? Data(contentsOf: url),
              let decoded = try? JSONDecoder().decode(ActionBrokerConfig.self, from: data) else {
            return ActionBrokerConfig()
        }
        return decoded
    }
}

struct ActionBrokerError: LocalizedError, Equatable {
    let status: Int
    let message: String
    var errorDescription: String? { message }

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

struct ActionBrokerExecutionReceipt: Equatable, Sendable {
    let detail: String
    let reference: String?
}

protocol ActionBrokerExecutor: Sendable {
    func execute(card: ActionBrokerCard, config: ActionBrokerConfig) async throws -> ActionBrokerExecutionReceipt
}

/// Production allowlisted local write adapter executor (strictly argv-only; no shell interpolation).
struct DefaultActionBrokerExecutor: ActionBrokerExecutor {
    static let dangerousEnvKeys: Set<String> = [
        "DYLD_INSERT_LIBRARIES", "DYLD_LIBRARY_PATH", "DYLD_FRAMEWORK_PATH", "DYLD_FALLBACK_LIBRARY_PATH",
        "LD_PRELOAD", "LD_LIBRARY_PATH", "NODE_OPTIONS", "PYTHONSTARTUP", "PYTHONPATH", "BASH_ENV", "ENV",
        "CANTRIP_BW_MASTER_PASSWORD", "BW_SESSION",
    ]

    func execute(card: ActionBrokerCard, config: ActionBrokerConfig) async throws -> ActionBrokerExecutionReceipt {
        switch card.kind {
        case .mailDraft:
            return try runMailScript(payload: card.payload, sendImmediately: false)
        case .mailSend:
            return try runMailScript(payload: card.payload, sendImmediately: true)
        case .messageSend:
            return try runMessageScript(payload: card.payload)
        case .calendarCreate:
            return try runCalendarScript(payload: card.payload)
        case .reminderCreate:
            return try runReminderScript(payload: card.payload)
        case .serviceRestart:
            return try runServiceRestart(payload: card.payload, config: config)
        case .safeScript:
            return try runSafeScript(payload: card.payload, config: config)
        case .gatesTrust:
            return try GatesApproval.approve(card.payload)
        case .clusterShare:
            return try await ClusterShareApproval.approve(card.payload)
        }
    }

    private func runMailScript(payload: ActionBrokerPayload, sendImmediately: Bool) throws -> ActionBrokerExecutionReceipt {
        let to = (payload.to ?? []).joined(separator: ",")
        let cc = (payload.cc ?? []).joined(separator: ",")
        let bcc = (payload.bcc ?? []).joined(separator: ",")
        let subject = payload.subject ?? ""
        let body = payload.body ?? ""
        let script = """
        on run argv
            set toList to item 1 of argv
            set ccList to item 2 of argv
            set bccList to item 3 of argv
            set subj to item 4 of argv
            set bodyText to item 5 of argv
            set shouldSend to (item 6 of argv) is "true"
            tell application "Mail"
                set msg to make new outgoing message with properties {subject:subj, content:bodyText & return, visible:(not shouldSend)}
                tell msg
                    repeat with addr in my splitCSV(toList)
                        make new to recipient at end of to recipients with properties {address:addr}
                    end repeat
                    repeat with addr in my splitCSV(ccList)
                        make new cc recipient at end of cc recipients with properties {address:addr}
                    end repeat
                    repeat with addr in my splitCSV(bccList)
                        make new bcc recipient at end of bcc recipients with properties {address:addr}
                    end repeat
                end tell
                if shouldSend then send msg
            end tell
            return "ok"
        end run
        on splitCSV(txt)
            if txt is "" then return {}
            set AppleScript's text item delimiters to ","
            set parts to text items of txt
            set AppleScript's text item delimiters to ""
            return parts
        end splitCSV
        """
        let res = try ProcessRunner.run("/usr/bin/osascript", ["-", to, cc, bcc, subject, body, sendImmediately ? "true" : "false"],
                                        input: Data(script.utf8), errorOutput: .capture, timeout: 30)
        guard res.succeeded else {
            throw ActionBrokerError(500, res.errorText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                    ? "Mail adapter exited with status \(res.status)."
                                    : String(res.errorText.prefix(240)))
        }
        return ActionBrokerExecutionReceipt(
            detail: sendImmediately ? "Sent email to \(to)." : "Created Mail draft to \(to).",
            reference: subject.isEmpty ? nil : "Subject: \(subject)"
        )
    }

    private func runMessageScript(payload: ActionBrokerPayload) throws -> ActionBrokerExecutionReceipt {
        guard let recipient = payload.recipient, let body = payload.body else {
            throw ActionBrokerError(400, "Message action requires recipient and body.")
        }
        let script = """
        on run argv
            set targetHandle to item 1 of argv
            set msgBody to item 2 of argv
            tell application "Messages"
                set targetService to 1st account whose service type = iMessage
                set targetBuddy to participant targetHandle of targetService
                send msgBody to targetBuddy
            end tell
            return "ok"
        end run
        """
        let res = try ProcessRunner.run("/usr/bin/osascript", ["-", recipient, body],
                                        input: Data(script.utf8), errorOutput: .capture, timeout: 30)
        guard res.succeeded else {
            throw ActionBrokerError(500, String(res.errorText.prefix(240)))
        }
        return ActionBrokerExecutionReceipt(detail: "Sent message to \(recipient).", reference: recipient)
    }

    private func runCalendarScript(payload: ActionBrokerPayload) throws -> ActionBrokerExecutionReceipt {
        guard let title = payload.title, let startISO = payload.startISO else {
            throw ActionBrokerError(400, "Calendar action requires title and startISO.")
        }
        let calName = payload.calendar ?? "Calendar"
        let endISO = payload.endISO ?? startISO
        let notes = payload.notes ?? ""
        let script = """
        on run argv
            set calName to item 1 of argv
            set evtTitle to item 2 of argv
            set startEpoch to (item 3 of argv) as number
            set endEpoch to (item 4 of argv) as number
            set evtNotes to item 5 of argv
            set baseDate to date "Thursday, January 1, 1970 at 12:00:00 AM"
            set sDate to baseDate + startEpoch
            set eDate to baseDate + endEpoch
            tell application "Calendar"
                tell calendar calName
                    make new event with properties {summary:evtTitle, start date:sDate, end date:eDate, description:evtNotes}
                end tell
            end tell
            return "ok"
        end run
        """
        let fmt = ISO8601DateFormatter()
        guard let startDate = fmt.date(from: startISO) else {
            throw ActionBrokerError(400, "Invalid ISO-8601 startISO date.")
        }
        let endDate = fmt.date(from: endISO) ?? startDate.addingTimeInterval(3600)
        let res = try ProcessRunner.run(
            "/usr/bin/osascript",
            ["-", calName, title, String(Int(startDate.timeIntervalSince1970)), String(Int(endDate.timeIntervalSince1970)), notes],
            input: Data(script.utf8), errorOutput: .capture, timeout: 30
        )
        guard res.succeeded else {
            throw ActionBrokerError(500, String(res.errorText.prefix(240)))
        }
        return ActionBrokerExecutionReceipt(detail: "Created calendar event “\(title)” in \(calName).", reference: startISO)
    }

    private func runReminderScript(payload: ActionBrokerPayload) throws -> ActionBrokerExecutionReceipt {
        guard let title = payload.title else {
            throw ActionBrokerError(400, "Reminder action requires title.")
        }
        let listName = payload.list ?? "Reminders"
        let notes = payload.notes ?? ""
        let script = """
        on run argv
            set listName to item 1 of argv
            set remTitle to item 2 of argv
            set remNotes to item 3 of argv
            tell application "Reminders"
                tell list listName
                    make new reminder with properties {name:remTitle, body:remNotes}
                end tell
            end tell
            return "ok"
        end run
        """
        let res = try ProcessRunner.run("/usr/bin/osascript", ["-", listName, title, notes],
                                        input: Data(script.utf8), errorOutput: .capture, timeout: 30)
        guard res.succeeded else {
            throw ActionBrokerError(500, String(res.errorText.prefix(240)))
        }
        return ActionBrokerExecutionReceipt(detail: "Created reminder “\(title)” in \(listName).", reference: listName)
    }

    private func runServiceRestart(payload: ActionBrokerPayload, config: ActionBrokerConfig) throws -> ActionBrokerExecutionReceipt {
        guard let serviceID = payload.serviceID, let entry = config.services[serviceID] else {
            throw ActionBrokerError(403, "Service ID “\(payload.serviceID ?? "")” is not in the operator ActionBroker allowlist.")
        }
        let target = entry.target.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !target.isEmpty, !target.contains(" "), !target.contains(";") else {
            throw ActionBrokerError(400, "Invalid service target configuration.")
        }
        let res: ProcessRunner.Result
        switch entry.driver.lowercased() {
        case "launchd":
            res = try ProcessRunner.run("/bin/launchctl", ["kickstart", "-k", target], errorOutput: .capture, timeout: 30)
        case "docker":
            guard let docker = ToolLocator.loginShellPath("docker") else {
                throw ActionBrokerError(500, "Docker CLI not found on this host.")
            }
            res = try ProcessRunner.run(docker, ["restart", target], errorOutput: .capture, timeout: 45)
        default:
            throw ActionBrokerError(400, "Unsupported service driver “\(entry.driver)”.")
        }
        guard res.succeeded else {
            throw ActionBrokerError(500, "Service restart failed: \(String(res.errorText.prefix(240)))")
        }
        return ActionBrokerExecutionReceipt(detail: "Restarted \(entry.displayName ?? serviceID).", reference: target)
    }

    /// Executes an operator-allowlisted script with pinned SHA-256 hash, owner/mode checks,
    /// immutable staging copy to defeat symlink/replacement TOCTOU, scrubbed env, and argv-only execution.
    func runSafeScript(payload: ActionBrokerPayload, config: ActionBrokerConfig) throws -> ActionBrokerExecutionReceipt {
        guard let scriptID = payload.scriptID, let entry = config.scripts[scriptID] else {
            throw ActionBrokerError(403, "Script ID “\(payload.scriptID ?? "")” is not in the operator ActionBroker allowlist.")
        }
        let resolvedURL = URL(fileURLWithPath: (entry.path as NSString).expandingTildeInPath).resolvingSymlinksInPath()
        let fd = open(resolvedURL.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else {
            throw ActionBrokerError(403, "Safe script could not be opened safely (missing or symlink).")
        }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw ActionBrokerError(403, "Safe script must be a regular file.")
        }
        guard st.st_uid == getuid() else {
            throw ActionBrokerError(403, "Safe script must be owned by the current user.")
        }
        guard (st.st_mode & (S_IWGRP | S_IWOTH)) == 0 else {
            throw ActionBrokerError(403, "Safe script must not be group- or world-writable.")
        }
        guard st.st_size <= 2 * 1_048_576 else {
            throw ActionBrokerError(400, "Safe script exceeds 2 MiB size cap.")
        }
        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let bytes = try fh.readToEnd() ?? Data()
        let actualHash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        guard Self.constantTimeEquals(actualHash, entry.sha256.lowercased()) else {
            throw ActionBrokerError(403, "Safe script SHA-256 mismatch — refusing execution.")
        }

        // Validate every supplied arg key against the fixed allowlist.
        let allowedKeys = Set(entry.allowedArgKeys)
        var argv: [String] = []
        if let args = payload.args {
            for key in args.keys.sorted() {
                guard allowedKeys.contains(key) else {
                    throw ActionBrokerError(403, "Argument “\(key)” is not allowlisted for script “\(scriptID)”.")
                }
                let val = args[key] ?? ""
                guard !val.contains("\0"), val.count <= 1024 else {
                    throw ActionBrokerError(400, "Invalid argument value for “\(key)”.")
                }
                argv.append("--\(key)")
                argv.append(val)
            }
        }

        // Stage an immutable private 0700 copy so the source cannot be swapped between hash check and exec.
        let stageDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("cantrip-safe-script-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stageDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stageDir) }
        let stagedPath = stageDir.appendingPathComponent("run").path
        let outFD = open(stagedPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o700)
        guard outFD >= 0 else {
            throw ActionBrokerError(500, "Failed to create immutable staging copy for safe script.")
        }
        let wroteAll = bytes.withUnsafeBytes { raw -> Bool in
            guard let base = raw.baseAddress else { return true }
            var remaining = raw.count
            var offset = 0
            while remaining > 0 {
                let n = write(outFD, base.advanced(by: offset), remaining)
                if n <= 0 { return false }
                remaining -= n
                offset += n
            }
            return true
        }
        close(outFD)
        guard wroteAll else {
            throw ActionBrokerError(500, "Failed writing immutable staging copy for safe script.")
        }

        var env = ProcessInfo.processInfo.environment
        for key in Self.dangerousEnvKeys { env.removeValue(forKey: key) }
        env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        let timeout = TimeInterval(min(max(entry.timeoutSeconds ?? 60, 5), 300))
        let res = try ProcessRunner.run(
            stagedPath,
            argv,
            environment: env,
            directory: URL(fileURLWithPath: (entry.workingDirectory as NSString).expandingTildeInPath),
            errorOutput: .capture,
            timeout: timeout
        )
        guard res.succeeded else {
            let err = String((res.errorText.isEmpty ? res.text : res.errorText).prefix(240))
            throw ActionBrokerError(500, "Script “\(scriptID)” failed (exit \(res.status)): \(err)")
        }
        let outLine = res.text.split(whereSeparator: { $0.isNewline }).first.map { String($0.prefix(160)) }
        return ActionBrokerExecutionReceipt(
            detail: "Ran safe script \(entry.displayName ?? scriptID).",
            reference: outLine
        )
    }

    static func constantTimeEquals(_ a: String, _ b: String) -> Bool {
        let ab = Array(a.utf8)
        let bb = Array(b.utf8)
        guard ab.count == bb.count else { return false }
        var diff: UInt8 = 0
        for i in 0..<ab.count { diff |= ab[i] ^ bb[i] }
        return diff == 0
    }
}

// MARK: - ActionBroker Coordinator

@MainActor
final class ActionBroker {
    static let shared = ActionBroker()

    private(set) var cards: [UUID: ActionBrokerCard] = [:] {
        didSet {
            guard cards != oldValue else { return }
            revision = UUID()
            NotificationCenter.default.post(name: .cantripHomeSectionsDidChange, object: nil)
        }
    }
    /// Moves with every change to a card (`approvalsRevision` in the Home revisions).
    private(set) var revision = UUID()
    /// A new card waits for its owner; an open one was answered or ran out (`HostServices`).
    var onRaised: (ActionBrokerCard) -> Void = { _ in }
    var onResolved: (ActionBrokerCard) -> Void = { _ in }
    private var expiry: Task<Void, Never>?
    var executor: any ActionBrokerExecutor = DefaultActionBrokerExecutor()
    var configProvider: () -> ActionBrokerConfig = { ActionBrokerConfig.load() }
    var storageURL: URL = CantripPaths.cache
        .appendingPathComponent("action-broker", isDirectory: true)
        .appendingPathComponent("actions.json")
    var auditLogURL: URL = CantripPaths.cache
        .appendingPathComponent("action-broker", isDirectory: true)
        .appendingPathComponent("audit.jsonl")
    var now: () -> Date = Date.init
    weak var manager: SessionManager?

    private static let allowedHumanGestures: Set<String> = ["human_ui", "mac_panel", "watch", "phone"]

    init() {
        loadFromDisk()
    }

    func attach(manager: SessionManager) {
        self.manager = manager
        scheduleExpiry()
    }

    func resetForTesting(storageDir: URL, config: ActionBrokerConfig, executor: any ActionBrokerExecutor) {
        self.storageURL = storageDir.appendingPathComponent("actions.json")
        self.auditLogURL = storageDir.appendingPathComponent("audit.jsonl")
        self.configProvider = { config }
        self.executor = executor
        self.cards = [:]
        self.asking = nil
        self.confirmingClusterShare.removeAll()
    }

    func allCards(limit: Int = 50) -> [ActionBrokerCard] {
        expireOverdue()
        return cards.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit).map { $0 }
    }

    /// Every card still waiting for its owner, newest first, however old.
    func openCards() -> [ActionBrokerCard] {
        expireOverdue()
        return cards.values.filter(\.isOpen).sorted { ($0.createdAt, $0.id.uuidString) > ($1.createdAt, $1.id.uuidString) }
    }

    /// The tab or Home chat a card was raised in; nil when it's gone or the card came from outside a tab.
    func origin(of card: ActionBrokerCard) -> ChatSession? {
        guard let manager, let id = card.originSessionID else { return nil }
        return manager.managedSession(id: id)
    }

    /// A private tab's card is shown to no other device, also once that tab is closed.
    func staysOnThisMac(_ card: ActionBrokerCard) -> Bool {
        if card.fromPrivateTab == true { return true }
        guard let origin = origin(of: card) else { return false }
        return origin.isPrivate || origin.isLocalPrivate
    }

    /// The tab was made private: its cards stay private from then on.
    func tabBecamePrivate(_ sessionID: UUID) {
        let mine = cards.values.filter { $0.originSessionID == sessionID && $0.fromPrivateTab != true }
        guard !mine.isEmpty else { return }
        for card in mine { cards[card.id]?.fromPrivateTab = true }
        persist()
    }

    /// `GET /api/v1/actions/open`. Never the one-time approval value, whoever asks: the client that
    /// may use it reads it from the card itself. A private tab's cards stay on this Mac.
    func openSnapshot(onThisMac: Bool) -> [[String: Any]] {
        openCards().compactMap { card in
            let origin = origin(of: card)
            if !onThisMac, staysOnThisMac(card) { return nil }
            var object = card.snapshot(includeApprovalNonce: false)
            if let origin {
                object["originSessionID"] = origin.id.uuidString
                object["originTitle"] = origin.title
            }
            return object
        }
    }

    func card(id: UUID) -> ActionBrokerCard? {
        expireOverdue()
        return cards[id]
    }

    /// Creates a pending/held action card. NEVER executes or approves.
    @discardableResult
    func propose(
        _ proposal: ActionBrokerProposal,
        originSessionID: UUID? = nil,
        attachTo session: ChatSession? = nil,
        fromHost: Bool = false
    ) throws -> ActionBrokerCard {
        guard proposal.kind != .gatesTrust || fromHost else {
            throw ActionBrokerError(403, "Only Cantrip itself asks for approval of merge checks.")
        }
        guard proposal.kind != .clusterShare || fromHost else {
            throw ActionBrokerError(403, "Only Cantrip itself asks to share changed cluster settings.")
        }
        let payload = proposal.payload.normalized()
        try validate(kind: proposal.kind, payload: payload)
        let config = configProvider()
        let manifest = try resolveExecutionManifest(kind: proposal.kind, payload: payload, config: config)
        let currentTime = now()
        let id = UUID()
        let ttlMinutes = (proposal.kind == .gatesTrust || proposal.kind == .clusterShare) ? 30 * 24 * 60 : min(max(proposal.expiresInMinutes ?? 60, 5), 24 * 60)
        let digest = payload.canonicalDigest(actionID: id, revision: 1, kind: proposal.kind, manifest: manifest)
        let nonce = try Self.generateApprovalNonce()
        let findings = scanOutboundPrivacy(kind: proposal.kind, payload: payload)
        let state: ActionBrokerState = findings.isEmpty ? .pending : .held
        let target = payload.targetSummary(kind: proposal.kind)
        let title = proposal.title?.trimmingCharacters(in: .whitespacesAndNewlines)
        var card = ActionBrokerCard(
            id: id,
            kind: proposal.kind,
            title: (title?.isEmpty == false) ? title! : proposal.kind.verbTitle,
            targetSummary: target,
            payload: payload,
            resolvedManifest: manifest,
            revision: 1,
            payloadDigest: digest,
            approvalNonce: nonce,
            idempotencyKey: "act-\(id.uuidString)-r1",
            state: state,
            findings: findings.isEmpty ? nil : findings,
            detail: nil,
            resultReference: nil,
            executor: nil,
            originSessionID: originSessionID ?? session?.id,
            messageID: nil,
            edited: nil,
            createdAt: currentTime,
            expiresAt: currentTime.addingTimeInterval(TimeInterval(ttlMinutes * 60)),
            updatedAt: currentTime
        )
        if let session {
            var message = ChatMessage(role: .handoff, text: card.fallbackText)
            message.actionCard = card
            card.messageID = message.id
            session.messages.append(message)
        }
        if staysOnThisMac(card) { card.fromPrivateTab = true }
        cards[id] = card
        persist()
        appendAudit(event: "proposed", card: card, actor: originSessionID?.uuidString ?? "cli")
        WatchSurfaceStore.shared.publishActionBrokerCard(card)
        onRaised(card)
        return card
    }

    /// Edits an open action card's payload, creating a new revision, manifest snapshot, digest, and nonce.
    @discardableResult
    func edit(id: UUID, newPayload: ActionBrokerPayload) throws -> ActionBrokerCard {
        expireOverdue()
        guard var card = cards[id] else { throw ActionBrokerError(404, "Action card not found.") }
        guard card.isOpen else { throw ActionBrokerError(409, "Action card is already \(card.state.rawValue) and cannot be edited.") }
        guard card.kind != .gatesTrust else { throw ActionBrokerError(422, "This card can't be edited: it approves the file as committed.") }
        guard card.kind != .clusterShare else { throw ActionBrokerError(422, "This card can't be edited: it shares the exact pending cluster settings.") }
        let normalized = newPayload.normalized()
        try validate(kind: card.kind, payload: normalized)
        let manifest = try resolveExecutionManifest(kind: card.kind, payload: normalized, config: configProvider())
        card.payload = normalized
        card.resolvedManifest = manifest
        card.targetSummary = normalized.targetSummary(kind: card.kind)
        card.revision += 1
        card.payloadDigest = normalized.canonicalDigest(actionID: card.id, revision: card.revision, kind: card.kind, manifest: manifest)
        card.approvalNonce = try Self.generateApprovalNonce()
        card.idempotencyKey = "act-\(card.id.uuidString)-r\(card.revision)"
        let findings = scanOutboundPrivacy(kind: card.kind, payload: normalized)
        card.findings = findings.isEmpty ? nil : findings
        card.state = findings.isEmpty ? .pending : .held
        card.edited = true
        card.confirmUntil = nil
        card.updatedAt = now()
        cards[id] = card
        syncToSessionMessage(card)
        persist()
        appendAudit(event: "edited", card: card, actor: "human_ui")
        WatchSurfaceStore.shared.publishActionBrokerCard(card)
        return card
    }

    /// How to approve, for a client that brought no proof of its owner.
    static var waysToApprove: String {
        "Not approved yet. Approve with the latest Cantrip on your iPhone or iPad, which asks for Face ID or Touch ID, on your Apple Watch, or in Cantrip on \(SettingsManifest.displayName)."
    }

    /// Asks the owner on this Mac's screen. It waits for a person, so never on the main thread.
    private func confirmRemotePresence(_ card: ActionBrokerCard) async -> Bool {
        let prompt = presencePrompt
        return await withCheckedContinuation { done in
            DispatchQueue.global(qos: .userInitiated).async { done.resume(returning: prompt(card)) }
        }
    }
    /// The dialog itself, which blocks its thread until someone answers. Tests replace it.
    var presencePrompt: @Sendable (ActionBrokerCard) -> Bool = ActionBroker.defaultMacPresencePrompt
    /// The card this Mac is asking about: one dialog at a time.
    private(set) var asking: UUID?
    /// Cluster share cards currently awaiting Touch ID / password confirmation on this Mac.
    private var confirmingClusterShare: Set<UUID> = []

    /// Puts the question on this Mac's screen and returns at once. Yes approves exactly the revision that was
    /// asked about; the card says when nobody answered.
    func askOnThisMac(id: UUID, revision: Int, payloadDigest: String, executorLabel: String) throws -> ActionBrokerCard {
        guard var card = card(id: id) else { throw ActionBrokerError(404, "Action card not found.") }
        guard card.isOpen else { throw ActionBrokerError(409, "Action card was already \(card.state.rawValue).") }
        guard card.revision == revision, DefaultActionBrokerExecutor.constantTimeEquals(card.payloadDigest, payloadDigest) else {
            throw ActionBrokerError(409, "Action card changed. Review the updated preview before approving.")
        }
        guard Self.dialogText(card) != nil else {
            throw ActionBrokerError(409, "This is too long to show in full in a dialog. Read and approve it in Cantrip on \(SettingsManifest.displayName), or on your iPhone.")
        }
        guard asking == nil else { throw ActionBrokerError(409, "\(SettingsManifest.displayName) is already asking you to confirm an action. Answer that first.") }
        asking = id
        card.confirmUntil = Date().addingTimeInterval(90)
        note(card)
        Task {
            let confirmed = await confirmRemotePresence(card)
            asking = nil
            guard confirmed else {
                guard var current = cards[id], current.isOpen, current.revision == revision else { return }
                current.confirmUntil = Date()
                note(current)
                return
            }
            do {
                try await approve(id: id, revision: revision, payloadDigest: payloadDigest, approvalNonce: card.approvalNonce,
                                  gesture: "human_ui", executorLabel: executorLabel)
            } catch {
                Log.write("action broker: confirmed on this Mac but not approved: \(error.localizedDescription)")
            }
        }
        return card
    }

    private func note(_ card: ActionBrokerCard) {
        var card = card
        card.updatedAt = now()
        cards[card.id] = card
        syncToSessionMessage(card)
        persist()
    }

    /// All of what is being approved, or nil when it doesn't fit a dialog.
    nonisolated static func dialogText(_ card: ActionBrokerCard) -> String? {
        let preview = card.payload.previewLines(kind: card.kind).joined(separator: "\n")
        guard preview.count <= 2_000, preview.split(whereSeparator: \.isNewline).count <= 30, preview.filter(\.isNewline).count <= 40 else { return nil }
        return "A paired remote client requested approval for:\n\n\(card.explicitHeadline)\n\(card.kind.riskLabel)\n\n\(preview)"
    }

    nonisolated static func defaultMacPresencePrompt(_ card: ActionBrokerCard) -> Bool {
        guard let msg = dialogText(card) else { return false }
        let script = """
        on run argv
            set msg to item 1 of argv
            activate
            set choice to button returned of (display dialog msg with title "Cantrip — Confirm Action Broker Approval" buttons {"Cancel", "Approve"} default button "Cancel" cancel button "Cancel" with icon caution giving up after 90)
            return choice
        end run
        """
        guard let res = try? ProcessRunner.run("/usr/bin/osascript", ["-", msg], input: Data(script.utf8),
                                               errorOutput: .capture, timeout: 100),
              res.succeeded else { return false }
        return res.text == "Approve"
    }

    /// Explicitly approves and executes an open action card. Bound to revision + canonical digest
    /// (including snapshotted execution manifest) + single-use host-minted approvalNonce + server-verified provenance.
    @discardableResult
    func approve(
        id: UUID,
        revision: Int,
        payloadDigest: String,
        approvalNonce: String,
        gesture: String,
        executorLabel: String,
        phoneProofVerified: Bool = false
    ) async throws -> ActionBrokerCard {
        expireOverdue()
        guard Self.allowedHumanGestures.contains(gesture) else {
            throw ActionBrokerError(403, "Action Broker approval requires an authenticated human gesture.")
        }
        guard var card = cards[id] else { throw ActionBrokerError(404, "Action card not found.") }
        guard card.isOpen else {
            throw ActionBrokerError(409, "Action card was already \(card.state.rawValue).")
        }
        guard card.expiresAt > now() else {
            card.state = .expired
            card.updatedAt = now()
            cards[id] = card
            syncToSessionMessage(card)
            persist()
            resolved(card)
            throw ActionBrokerError(409, "Action card expired before approval.")
        }
        guard card.revision == revision,
              DefaultActionBrokerExecutor.constantTimeEquals(card.payloadDigest, payloadDigest),
              DefaultActionBrokerExecutor.constantTimeEquals(card.approvalNonce, approvalNonce) else {
            throw ActionBrokerError(409, "Action card changed or approval nonce invalid. Review the updated preview before approving.")
        }
        // Verify mutable config still matches the snapshotted execution manifest bound into the approved digest.
        let config = configProvider()
        let currentManifest = try resolveExecutionManifest(kind: card.kind, payload: card.payload, config: config)
        guard currentManifest == card.resolvedManifest else {
            throw ActionBrokerError(409, "Local adapter configuration changed since this action was proposed. Propose a fresh action card.")
        }

        // Signed cluster setting shares NEVER bypass owner biometric/password confirmation.
        if card.kind == .clusterShare {
            if gesture == "watch" {
                throw ActionBrokerError(403, "Cluster setting approvals require Touch ID or Face ID on your Mac or iPhone.")
            }
            if gesture == "phone" {
                guard phoneProofVerified else {
                    throw ActionBrokerError(403, "Cluster setting approval from a phone requires a verified Face ID or Touch ID proof.")
                }
                try ClusterShareApproval.verifyNoDrift(card.payload)
            } else {
                try ClusterShareApproval.verifyNoDrift(card.payload)
                guard !confirmingClusterShare.contains(id) else {
                    throw ActionBrokerError(409, "Already waiting for Touch ID or password confirmation for this card.")
                }
                confirmingClusterShare.insert(id)
                defer { confirmingClusterShare.remove(id) }
                let confirmed = await ClusterSettings.confirmOwner("share changed settings with all your devices")
                guard confirmed else {
                    throw ActionBrokerError(403, "Not confirmed, so nothing changed.")
                }
                expireOverdue()
                guard let refreshed = cards[id], refreshed.isOpen,
                      refreshed.expiresAt > now(),
                      refreshed.revision == revision,
                      DefaultActionBrokerExecutor.constantTimeEquals(refreshed.payloadDigest, payloadDigest),
                      DefaultActionBrokerExecutor.constantTimeEquals(refreshed.approvalNonce, approvalNonce) else {
                    throw ActionBrokerError(409, "Action card changed while waiting for confirmation. Review the updated preview before approving.")
                }
                try ClusterShareApproval.verifyNoDrift(refreshed.payload)
                card = refreshed
            }
        }

        // Single-consumption state transition before awaiting adapter I/O; burn nonce immediately.
        card.approvalNonce = ""
        card.state = .executing
        card.executor = executorLabel
        card.updatedAt = now()
        cards[id] = card
        syncToSessionMessage(card)
        persist()
        appendAudit(event: "approved", card: card, actor: gesture)

        let snapshotCard = card
        do {
            let receipt = try await executor.execute(card: snapshotCard, config: config)
            guard var current = cards[id] else { return snapshotCard }
            current.state = .succeeded
            current.detail = receipt.detail
            current.resultReference = receipt.reference
            current.updatedAt = now()
            cards[id] = current
            syncToSessionMessage(current)
            persist()
            appendAudit(event: "succeeded", card: current, actor: gesture)
            resolved(current)
            return current
        } catch {
            guard var current = cards[id] else { throw error }
            current.state = .failed
            current.detail = error.localizedDescription
            current.updatedAt = now()
            cards[id] = current
            syncToSessionMessage(current)
            persist()
            appendAudit(event: "failed", card: current, actor: gesture)
            resolved(current)
            return current
        }
    }

    @discardableResult
    func cancel(id: UUID, actor: String = "human_ui", detail: String? = nil) throws -> ActionBrokerCard {
        expireOverdue()
        guard var card = cards[id] else { throw ActionBrokerError(404, "Action card not found.") }
        guard card.isOpen else { throw ActionBrokerError(409, "Action card is already \(card.state.rawValue).") }
        card.state = .cancelled
        card.detail = detail ?? "Cancelled. Nothing was executed."
        card.updatedAt = now()
        cards[id] = card
        syncToSessionMessage(card)
        persist()
        appendAudit(event: "cancelled", card: card, actor: actor)
        resolved(card)
        if card.kind == .gatesTrust, !["host", "owner_cli"].contains(actor) { GatesApprovalCards.shared.declined(card) }
        if card.kind == .clusterShare, !["host", "owner_cli"].contains(actor) { ClusterShareApprovalCards.shared.declined(card) }
        return card
    }

    private func validate(kind: ActionBrokerKind, payload: ActionBrokerPayload) throws {
        switch kind {
        case .mailDraft, .mailSend:
            guard !(payload.to ?? []).isEmpty else { throw ActionBrokerError(422, "\(kind.rawValue) requires at least one `to` address.") }
            guard payload.subject != nil || payload.body != nil else { throw ActionBrokerError(422, "\(kind.rawValue) requires `subject` or `body`.") }
        case .messageSend:
            guard payload.recipient != nil, payload.body != nil else { throw ActionBrokerError(422, "message_send requires `recipient` and `body`.") }
        case .calendarCreate:
            guard payload.title != nil, payload.startISO != nil else { throw ActionBrokerError(422, "calendar_create requires `title` and `startISO`.") }
        case .reminderCreate:
            guard payload.title != nil else { throw ActionBrokerError(422, "reminder_create requires `title`.") }
        case .serviceRestart:
            guard let id = payload.serviceID, !id.isEmpty else { throw ActionBrokerError(422, "service_restart requires an allowlisted `serviceID`.") }
        case .safeScript:
            guard let id = payload.scriptID, !id.isEmpty else { throw ActionBrokerError(422, "safe_script requires an allowlisted `scriptID`.") }
        case .gatesTrust:
            guard GatesApproval.Version(payload) != nil || ProtectedFileApproval.Edit(payload) != nil else { throw ActionBrokerError(422, "gates_trust requires a repository, commit and hash.") }
        case .clusterShare:
            guard ClusterShareApproval.BoundShare(payload) != nil else { throw ActionBrokerError(422, "cluster_share requires valid bound setting keys and fingerprint.") }
        }
    }

    private func resolveExecutionManifest(
        kind: ActionBrokerKind,
        payload: ActionBrokerPayload,
        config: ActionBrokerConfig
    ) throws -> ActionBrokerResolvedManifest? {
        switch kind {
        case .serviceRestart:
            guard let id = payload.serviceID, let entry = config.services[id] else {
                throw ActionBrokerError(403, "Service ID “\(payload.serviceID ?? "")” is not in the operator ActionBroker allowlist.")
            }
            return ActionBrokerResolvedManifest(serviceDriver: entry.driver, serviceTarget: entry.target)
        case .safeScript:
            guard let id = payload.scriptID, let entry = config.scripts[id] else {
                throw ActionBrokerError(403, "Script ID “\(payload.scriptID ?? "")” is not in the operator ActionBroker allowlist.")
            }
            return ActionBrokerResolvedManifest(
                scriptPath: entry.path,
                scriptSHA256: entry.sha256.lowercased(),
                workingDirectory: entry.workingDirectory,
                allowedArgKeys: entry.allowedArgKeys.sorted(),
                timeoutSeconds: entry.timeoutSeconds ?? 60
            )
        default:
            return nil
        }
    }

    private static func generateApprovalNonce() throws -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        guard SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes) == errSecSuccess else {
            throw ActionBrokerError(500, "Secure random generator unavailable.")
        }
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    private func scanOutboundPrivacy(kind: ActionBrokerKind, payload: ActionBrokerPayload) -> [String] {
        guard let text = payload.outboundTextForPrivacyScan(kind: kind), !text.isEmpty else { return [] }
        let hits = PrivacyDetectors.scan(text)
        return hits.filter { $0.value > 0 }.map { $0.key.rawValue }.sorted()
    }

    private func expireOverdue() {
        let current = now()
        var changed = false
        for (id, var card) in cards where card.isOpen && card.expiresAt <= current {
            card.state = .expired
            card.updatedAt = current
            cards[id] = card
            syncToSessionMessage(card)
            resolved(card)
            changed = true
        }
        if changed { persist() }
    }

    /// Takes a card off every open list when its time is up, without anybody asking for it.
    private func scheduleExpiry() {
        expiry?.cancel()
        expiry = nil
        guard let next = cards.values.filter(\.isOpen).map(\.expiresAt).min() else { return }
        let wait = max(1, next.timeIntervalSince(now()) + 1)
        expiry = Task { [weak self] in
            try? await Task.sleep(for: .seconds(wait)) // check:allow-timer: one wake when the next open card's time is up
            guard !Task.isCancelled, let self else { return }
            self.expireOverdue()
            self.scheduleExpiry()
        }
    }

    /// An answered or overdue card leaves the Watch and takes its notification with it.
    private func resolved(_ card: ActionBrokerCard) {
        WatchSurfaceStore.shared.markActionBrokerResolved(card)
        onResolved(card)
    }

    private func syncToSessionMessage(_ card: ActionBrokerCard) {
        guard let session = origin(of: card) else { return }
        if let mid = card.messageID, let idx = session.messages.firstIndex(where: { $0.id == mid }) {
            session.messages[idx].actionCard = card
            session.messages[idx].text = card.fallbackText
            if (card.kind == .gatesTrust || card.kind == .clusterShare), !session.isStreaming { session.persistTranscript() }
        }
    }

    /// Older builds can't read a list that has a kind they don't know, so these cards have their own file.
    private var gatesCardsURL: URL { storageURL.deletingLastPathComponent().appendingPathComponent("gates-cards.json") }
    private var clusterShareCardsURL: URL { storageURL.deletingLastPathComponent().appendingPathComponent("cluster-share-cards.json") }

    func loadFromDisk() {
        let list = [storageURL, gatesCardsURL, clusterShareCardsURL].flatMap { url in
            (try? Data(contentsOf: url)).flatMap { try? JSONDecoder().decode([ActionBrokerCard].self, from: $0) } ?? []
        }
        for var card in list {
            // Any card interrupted mid-executing across a crash must not auto-retry ambiguously.
            if card.state == .executing || card.state == .approved {
                card.state = .failed
                card.detail = "Host restarted while executing; check target state before retrying."
            }
            cards[card.id] = card
        }
    }

    private func persist() {
        scheduleExpiry()
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        let buckets: [(url: URL, optional: Bool, matches: (ActionBrokerCard) -> Bool)] = [
            (storageURL, false, { $0.kind != .gatesTrust && $0.kind != .clusterShare }),
            (gatesCardsURL, true, { $0.kind == .gatesTrust }),
            (clusterShareCardsURL, true, { $0.kind == .clusterShare }),
        ]
        for bucket in buckets {
            // Open cards are always kept: one may be older than 200 finished ones.
            let mine = cards.values.filter(bucket.matches).sorted { $0.updatedAt > $1.updatedAt }
            let recent = mine.filter(\.isOpen) + mine.filter { !$0.isOpen }.prefix(200)
            if bucket.optional, recent.isEmpty, !FileManager.default.fileExists(atPath: bucket.url.path) { continue }
            guard let data = try? JSONEncoder().encode(Array(recent)) else { continue }
            try? data.write(to: bucket.url, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: bucket.url.path)
        }
    }

    private func appendAudit(event: String, card: ActionBrokerCard, actor: String) {
        let dir = auditLogURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        // Redacted audit log: never stores message bodies or private arguments.
        let entry: [String: Any] = [
            "at": ISODate.string(from: now()),
            "event": event,
            "actionID": card.id.uuidString,
            "kind": card.kind.rawValue,
            "revision": card.revision,
            "payloadDigest": card.payloadDigest,
            "state": card.state.rawValue,
            "actor": actor,
            "targetSummary": String(card.targetSummary.prefix(80)),
        ]
        if let data = try? JSONSerialization.data(withJSONObject: entry, options: [.sortedKeys]),
           var line = String(data: data, encoding: .utf8) {
            line.append("\n")
            if FileManager.default.fileExists(atPath: auditLogURL.path),
               let handle = try? FileHandle(forWritingTo: auditLogURL) {
                defer { try? handle.close() }
                _ = try? handle.seekToEnd()
                try? handle.write(contentsOf: Data(line.utf8))
            } else {
                try? Data(line.utf8).write(to: auditLogURL)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: auditLogURL.path)
            }
        }
    }

    /// CLI handler for `cantrip action list|status|propose|cancel` (strictly NO `approve` CLI command!).
    func handleCLI(_ request: [String: Any]) -> [String: Any] {
        do {
            switch request["action"] as? String {
            case "list", nil:
                // CLI never receives approvalNonce so non-UI scripts cannot forge approvals.
                return ["actions": allCards().map { $0.snapshot(includeApprovalNonce: false) }]
            case "status":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw),
                      let found = card(id: id) else {
                    throw ActionBrokerError(404, "Action card not found.")
                }
                return ["action": found.snapshot(includeApprovalNonce: false)]
            case "propose":
                guard let payloadText = request["payload"] as? String else {
                    throw ActionBrokerError(400, "Provide a JSON proposal.")
                }
                let proposal = try CantripHomeProtocol.decode(ActionBrokerProposal.self, from: payloadText)
                let fromID = (request["from"] as? String).flatMap(UUID.init(uuidString:))
                let session = fromID.flatMap { id in manager?.sessions.first { $0.id == id } } ?? manager?.homeSession
                let created = try propose(proposal, originSessionID: fromID, attachTo: session)
                return ["ok": true, "action": created.snapshot(includeApprovalNonce: false)]
            case "cancel":
                guard let raw = request["id"] as? String, let id = UUID(uuidString: raw) else {
                    throw ActionBrokerError(400, "Provide an action card UUID.")
                }
                guard let targetCard = card(id: id),
                      targetCard.kind != .gatesTrust,
                      targetCard.kind != .clusterShare else {
                    if card(id: id) == nil { throw ActionBrokerError(404, "Action card not found.") }
                    throw ActionBrokerError(403, "Only the owner answers this card, in Cantrip.")
                }
                let updated = try cancel(id: id, actor: "cli")
                return ["ok": true, "action": updated.snapshot(includeApprovalNonce: false)]
            default:
                throw ActionBrokerError(403, "Unknown or prohibited CLI action. Approvals require explicit human confirmation in Cantrip UI or Apple Watch.")
            }
        } catch {
            return ["error": error.localizedDescription]
        }
    }
}

// MARK: - Home Block Integration (`cantrip-action`)

@MainActor
enum CantripHomeActionBlocks {
    static var protocolGuidance: String {
        """
        Approval-gated local write actions (`cantrip-action` block or `cantrip action propose`):
        - Use a `cantrip-action` block whenever you want to propose a local write action (never auto-approved; always waits for explicit human Approve / Edit / Cancel in Cantrip or Apple Watch).
        - Allowed kinds: `mail_draft`, `mail_send`, `message_send`, `calendar_create`, `reminder_create`, `service_restart` (configured `serviceID` only), `safe_script` (configured `scriptID` only).
        - Block schema (`cantrip-action`): `{"kind":"mail_draft|mail_send|message_send|calendar_create|reminder_create|service_restart|safe_script","title":"short title","payload":{"to":["..."],"subject":"...","body":"...","recipient":"...","title":"...","startISO":"...","endISO":"...","attendees":[],"serviceID":"...","scriptID":"...","args":{},"reason":"..."}}`.
        - For one-off Bitwarden secret execution, use `cantrip secret run --bitwarden ITEM -- COMMAND [ARGS...]` (prompts explicit per-run human approval, injects credentials into child env only, masks output, and relocks Bitwarden immediately on exit).
        """
    }

    static func apply(_ payload: String, session: ChatSession) throws -> String {
        guard !session.isPrivate, !session.isLocalPrivate, !session.isCantripHomeBackgroundLog else {
            throw CantripHomeError(403, "This session cannot propose Action Broker cards.")
        }
        let proposal = try CantripHomeProtocol.decode(ActionBrokerProposal.self, from: payload)
        let card = try ActionBroker.shared.propose(proposal, originSessionID: session.id, attachTo: session)
        return card.state == .held
            ? "Action card queued for review (**\(card.explicitHeadline)** — held by Privacy Gate until approved)."
            : "Action card awaiting your approval: **\(card.explicitHeadline)**."
    }
}
