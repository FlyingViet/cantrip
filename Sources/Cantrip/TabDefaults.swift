import Foundation

/// The UserDefaults keys Cantrip keeps for each tab. Removing a tab goes through `removeAll`,
/// so a key added here can't be left behind.
enum TabDefaults {
    static func workdir(_ id: UUID) -> String { "workdir-\(id.uuidString)" }
    static func claudeSession(_ id: UUID) -> String { "claudeSessionID-\(id.uuidString)" }
    static func codexSession(_ id: UUID) -> String { "codexSessionID-\(id.uuidString)" }
    static func antigravitySession(_ id: UUID) -> String { "agySessionID-\(id.uuidString)" }
    static func acpSession(_ id: UUID) -> String { "acpSessionID-\(id.uuidString)" }
    /// The tab's Copilot session, its settings and the turns it has seen (CopilotBackend).
    static func copilotSession(_ id: UUID) -> String { "copilotSession-\(id.uuidString)" }
    static func lastRunOutcome(_ id: UUID) -> String { "lastRunOutcome-\(id.uuidString)" }
    static func queuePaused(_ id: UUID) -> String { "queuePaused-\(id.uuidString)" }
    /// Messages deleted from the tab, so paired clients drop their cached copies.
    static func deletedMessages(_ id: UUID) -> String { "deletedMessages-\(id.uuidString)" }
    /// Why the tab stays on this Mac in a cluster, and until when another device checked it (`TabPin`).
    static func devicePin(_ id: UUID) -> String { "devicePin-\(id.uuidString)" }
    static func devicePinChecked(_ id: UUID) -> String { "devicePinChecked-\(id.uuidString)" }

    /// A council seat's native session, by seat and model so replacing a seat never resumes a
    /// different model's session.
    static func councilClaude(_ id: UUID, seat: Int, model: String) -> String {
        "\(councilClaudePrefix(id))-\(seat)-\(model)"
    }

    static func councilCodex(_ id: UUID, seat: Int, model: String) -> String {
        "\(councilCodexPrefix(id))-\(seat)-\(model)"
    }

    static func councilAntigravity(_ id: UUID, seat: Int, model: String) -> String {
        "\(councilAntigravityPrefix(id))-\(seat)-\(model)"
    }

    static func councilACP(_ id: UUID, seat: Int, model: String) -> String {
        "\(councilACPPrefix(id))-\(seat)-\(model)"
    }

    private static func councilClaudePrefix(_ id: UUID) -> String { "councilClaude-\(id.uuidString)" }
    private static func councilCodexPrefix(_ id: UUID) -> String { "councilCodex-\(id.uuidString)" }
    private static func councilAntigravityPrefix(_ id: UUID) -> String { "councilAgy-\(id.uuidString)" }
    private static func councilACPPrefix(_ id: UUID) -> String { "councilACP-\(id.uuidString)" }

    /// Every key above for `id`. Council seats are found by prefix, whatever their count or models.
    static func removeAll(for id: UUID, in defaults: UserDefaults = .standard) {
        for key in [workdir(id), claudeSession(id), codexSession(id), antigravitySession(id), acpSession(id), copilotSession(id),
                    lastRunOutcome(id), deletedMessages(id), devicePin(id), devicePinChecked(id)] {
            defaults.removeObject(forKey: key)
        }
        defaults.removeObject(forKey: claudeSession(id) + ClaudeCostLedger.keySuffix)
        for base in [codexSession(id), acpSession(id)] {
            for suffix in [".folder", ".profile", ".seenTurns"] {
                defaults.removeObject(forKey: base + suffix)
            }
        }
        removeCouncilSeats(for: id, in: defaults)
    }

    /// Council seats' saved sessions for `id`, so a new conversation doesn't resume them.
    static func removeCouncilSeats(for id: UUID, in defaults: UserDefaults = .standard) {
        let council = [councilClaudePrefix(id), councilCodexPrefix(id), councilAntigravityPrefix(id), councilACPPrefix(id)]
        for key in defaults.dictionaryRepresentation().keys where council.contains(where: key.hasPrefix) {
            defaults.removeObject(forKey: key)
        }
    }
}
