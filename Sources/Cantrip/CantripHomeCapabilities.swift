import Foundation

/// Central registry for Cantrip Home's extended capability guidance and startup attachments so
/// `CantripHome.swift` stays concise as new protocol blocks and host subsystems are added.
@MainActor
enum CantripHomeCapabilities {
    static var protocolGuidance: String {
        [
            CantripHomeTabControlBlocks.protocolGuidance,
            CantripHomeActionBlocks.protocolGuidance,
            CantripHomeTriggerBlocks.protocolGuidance,
            CantripHandoffChaining.protocolGuidance,
            HardwareLeaseEvaluator.protocolGuidance,
            CantripHomeRunCompareBlocks.protocolGuidance,
        ].joined(separator: "\n\n")
    }

    static func attach(manager: SessionManager) {
        ActionBroker.shared.attach(manager: manager)
        EventTriggerEngine.shared.attach(manager: manager)
        RunMetricLedger.shared.attach(manager: manager)
        BitwardenVaultGuard.recoverOnStartup()
    }

    static func applyBlock(_ block: CantripHomeBlock, session: ChatSession) throws -> String {
        switch block.kind {
        case .tabControl:
            return try CantripHomeTabControlBlocks.apply(block.payload, allowed: session.isAttendedHomeOrFamiliar, from: session.id)
        case .action:
            return try CantripHomeActionBlocks.apply(block.payload, session: session)
        case .trigger:
            return try CantripHomeTriggerBlocks.apply(block.payload, allowed: session.isAttendedHomeOrFamiliar)
        case .runCompare:
            return try CantripHomeRunCompareBlocks.apply(block.payload, session: session)
        default:
            throw CantripHomeError(400, "Unsupported capability block \(block.kind.rawValue).")
        }
    }
}
