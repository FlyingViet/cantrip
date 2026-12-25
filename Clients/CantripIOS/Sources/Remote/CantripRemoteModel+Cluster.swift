import Foundation
import LocalAuthentication

/// Following a cluster's coordinator (`CantripClusterFollower`), for the selected device.
@MainActor
extension CantripRemoteModel {
    func unbindCluster() {
        clusterFollower?.stop()
        clusterFollower = nil
        if followedDevice != nil { followedDevice = nil }
        if clusterTakeover != nil { clusterTakeover = nil }
    }

    /// This device's own Cantrip needs none of it: the Home window belongs to it, whoever coordinates.
    func bindCluster() {
        unbindCluster()
        guard let token, let server = servers.selected, server.id == selectedServerID, server.id != localServerID else { return }
        let id = server.id, profiles = servers
        clusterFollower = CantripClusterFollower(saved: profiles.clusterPairing(for: server), .init(
            token: token, name: CantripClusterFollower.deviceName, kind: CantripClusterFollower.deviceKind,
            tailscaleOnly: tailscaleOnly,
            homeRoutes: { [weak self] in self?.pairedRoutes ?? [] },
            ask: { [weak self] transport, proof, path, body in
                guard let self else { throw CancellationError() }
                var api = CantripRemoteAPI(transport: transport, token: token, urlSession: self.urlSession,
                                           networkProfile: self.networkMonitor.currentProfile, accessToken: self.scopedAccessToken)
                api.proof = proof
                return try await api.ask(path, body: body)
            },
            save: { [weak self] pairing in
                let first = pairing != nil && profiles.servers.first { $0.id == id }.map { profiles.clusterPairing(for: $0) == nil } == true
                try? profiles.saveClusterPairing(pairing, for: id)
                // Under its own key, the cluster keeps where to send this app's alerts.
                if first { self?.refreshCompletionNotificationRegistration(force: true) }
            },
            onMove: { [weak self] in self?.clusterMoved() },
            onOffer: { [weak self] in
                guard let self, self.clusterTakeover != self.clusterFollower?.offer else { return }
                self.clusterTakeover = self.clusterFollower?.offer
            }
        ))
        followedDevice = clusterFollower?.device
    }

    /// Runs `operation` on the device that coordinates. When it can't be reached and another one took over, it runs
    /// there once more if that can't do anything twice.
    func followingLeader<T>(repeats: Bool, _ operation: () async throws -> T) async throws -> T {
        let generation = configurationGeneration
        if let clusterFollower, clusterFollower.lost {
            await clusterFollower.recover()
            guard generation == configurationGeneration else { throw CancellationError() }
        }
        updateRoutes()
        do { return try await operation() } catch {
            guard let clusterFollower, clusterFollower.saved?.main == true else { throw error }
            let unsent = switch error {
            case CantripRemoteError.notSent, CantripRemoteError.unreached: true
            default: false
            }
            guard unsent || CantripRemoteError.isRouteFailure(error), await clusterFollower.findLeader(), repeats || unsent else { throw error }
            try Task.checkCancellation()
            guard generation == configurationGeneration else { throw CancellationError() }
            updateRoutes()
            return try await operation()
        }
    }

    /// Lets the standby take over, after one Face ID or Touch ID check. Nil when it did; otherwise why not.
    func approveTakeover(_ takeover: CantripClusterTakeover, key: ClusterApprovalKey? = nil) async -> String? {
        guard let clusterFollower else { return "Not connected." }
        let key = key ?? ClusterApprovalKey()
        guard let me = key.approver(name: "") else {
            return "This device isn't set up to approve. On \(takeover.name), run: cantrip cluster promote"
        }
        do {
            try await clusterFollower.takeOver(takeover, signer: me.id) { text in
                try await key.sign(reason: "Let \(takeover.name) take over from \(takeover.fromName)") { _ in text }.signature
            }
            requestRefresh()
            return nil
        } catch let refused as CantripClusterFollower.Refused {
            return refused.message
        } catch is CancellationError {
            return "Not confirmed, so nothing changed."
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            return "Not confirmed, so nothing changed."
        } catch { return error.localizedDescription }
    }

    /// Everything kept to ask "has it changed since?" was another device's: read it whole once.
    func clusterMoved() {
        followedDevice = clusterFollower?.device
        stopSSEStream(clearUnsupported: true)
        listingInHand = nil
        hostHomeRevisions = nil
        syncedHomeRevisions = CantripHomeSectionRevisions()
        savedCopyHomeRevisions = CantripHomeSectionRevisions()
        homeTasksFetched = nil
        homeArtifactsFetched = nil
        homeViewsFetched = nil
        homeSpacesFetched = nil
        homeUpcomingFetched = nil
        homeGoalsFetched = nil
        homeLeasesFetched = nil
        homeDecisionsFetched = nil
        homeLiveCards = nil
        agentsRevision = nil
        rulesRevision = nil
        forceFullResyncSessionIDs.formUnion(detailCache.keys)
        for id in detailCache.keys { detailCache[id]?.latestSeq = nil }
        if selectedSession?.latestSeq != nil { selectedSession?.latestSeq = nil }
        activeTransport = nil
        router.clearCooldowns()
        updateRoutes()
        refreshCompletionNotificationRegistration(force: true)
        requestRefresh()
    }
}
