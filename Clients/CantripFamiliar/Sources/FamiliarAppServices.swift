import Foundation

/// Process-wide owner for Familiar's paired host connection and store so both the SwiftUI phone
/// window and a cold-launched CarPlay scene share one `CantripRemoteModel`, one `FamiliarStore`,
/// and exclusive voice-session ownership.
@MainActor
final class FamiliarAppServices {
    enum VoiceOwner: Equatable {
        case phone
        case carPlay
    }

    static let shared = FamiliarAppServices()

    let env: HermesEnv
    let store: FamiliarStore
    let remoteModel: CantripRemoteModel

    private(set) var activeVoiceOwner: VoiceOwner?
    var onYieldPhoneVoice: (() -> Void)?
    var onYieldCarPlayVoice: (() -> Void)?

    private var carPlayRefreshTask: Task<Void, Never>?

    init(
        env: HermesEnv? = nil,
        store: FamiliarStore? = nil,
        remoteModel: CantripRemoteModel? = nil
    ) {
        self.env = env ?? HermesEnv()
        self.store = store ?? FamiliarStore()
        if let remoteModel {
            self.remoteModel = remoteModel
        } else {
            #if DEBUG
            self.remoteModel = CantripRemoteModel(
                liveStatus: .shared,
                savedCopy: .onDevice(),
                outboxStore: .shared,
                authorizeSensitiveAction: CantripUITestFixtures.authorizeSensitiveAction
            )
            #else
            self.remoteModel = CantripRemoteModel(
                liveStatus: .shared,
                savedCopy: .onDevice(),
                outboxStore: .shared
            )
            #endif
        }
        self.remoteModel.defaultDestinationOnServerSwitch = .familiar
    }

    /// Prepares the shared model and store when CarPlay connects without starting the phone
    /// foreground polling loop.
    func prepareForCarPlay() {
        remoteModel.defaultDestinationOnServerSwitch = .familiar
        store.attach(to: remoteModel, startPolling: false)
        carPlayRefreshTask?.cancel()
        guard remoteModel.isConfigured else { return }
        carPlayRefreshTask = Task { [weak self] in
            guard let self else { return }
            await self.store.restoreConversation()
            guard !Task.isCancelled else { return }
            await self.store.refreshAll(silent: true)
        }
    }

    func finishCarPlayRefresh() {
        carPlayRefreshTask?.cancel()
        carPlayRefreshTask = nil
    }

    /// Claims exclusive `.playAndRecord` voice ownership for the requested scene, asking the
    /// other scene to stop and deactivate its audio session first if it holds voice.
    func claimVoice(for owner: VoiceOwner) {
        if let current = activeVoiceOwner, current != owner {
            switch current {
            case .phone:
                onYieldPhoneVoice?()
            case .carPlay:
                onYieldCarPlayVoice?()
            }
        }
        activeVoiceOwner = owner
    }

    func releaseVoice(for owner: VoiceOwner) {
        if activeVoiceOwner == owner {
            activeVoiceOwner = nil
        }
    }
}
