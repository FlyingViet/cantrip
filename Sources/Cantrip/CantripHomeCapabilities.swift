import Foundation

/// Central registry for Cantrip Home's extended capability guidance and startup attachments so
/// `CantripHome.swift` stays concise as new protocol blocks and host subsystems are added.
@MainActor
enum CantripHomeCapabilities {
    static var protocolGuidance: String {
        [
            CantripHomeTabControlBlocks.protocolGuidance,
            CantripHomeActionBlocks.protocolGuidance,
        ].joined(separator: "\n\n")
    }

    static func attach(manager: SessionManager) {
        ActionBroker.shared.attach(manager: manager)
        BitwardenVaultGuard.recoverOnStartup()
    }
}
