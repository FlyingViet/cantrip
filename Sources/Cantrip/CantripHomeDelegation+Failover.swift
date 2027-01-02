import Foundation
#if canImport(CantripCluster)
import CantripCluster
#endif

extension CantripHomeDelegations {
    nonisolated static let failoverGraceSeconds: TimeInterval = 90

    func noteCoordinatorTakeover(now: Date = Date()) {
        failoverGraceUntil = now.addingTimeInterval(Self.failoverGraceSeconds)
    }

    func clearFailoverGraceForTests() {
        failoverGraceUntil = nil
    }

    /// True when a missing local session must NOT cancel an active handoff because the tab runs on
    /// another cluster device, is mid-move, Home is still opening/away, or we are inside the
    /// post-takeover re-discovery grace window.
    nonisolated static func shouldPreserveMissingTarget(
        isAway: Bool,
        isMoving: Bool,
        isPlacedInKernel: Bool,
        homeIsElsewhereOrOpening: Bool,
        failoverGraceUntil: Date?,
        now: Date
    ) -> Bool {
        if isAway || isMoving || isPlacedInKernel || homeIsElsewhereOrOpening { return true }
        if let until = failoverGraceUntil, now < until { return true }
        return false
    }

    func shouldPreserveMissingTarget(_ tabID: UUID, parentTabID: UUID? = nil, now: Date) -> Bool {
        let ids = [tabID] + (parentTabID.map { [$0] } ?? [])
        let isAway = ids.contains { TabPlacements.away($0) != nil }
        let isMoving = ids.contains { TabPlacements.movingTo($0) != nil }
        let isPlacedInKernel: Bool = {
            #if canImport(CantripCluster)
            let host = ClusterSettings.host
            guard ClusterSettings.membership == nil, host.hasCluster else { return false }
            return host.withKernel { k in
                guard let me = k.coordinatorId else { return false }
                return ids.contains { id in
                    let key = id.uuidString
                    guard k.knowsSession(key) else { return false }
                    let s = k.session(key)
                    return !s.closed && s.deviceId != me
                }
            } ?? false
            #else
            return false
            #endif
        }()
        return Self.shouldPreserveMissingTarget(
            isAway: isAway,
            isMoving: isMoving,
            isPlacedInKernel: isPlacedInKernel,
            homeIsElsewhereOrOpening: HomeRole.memoryIsCopy,
            failoverGraceUntil: failoverGraceUntil,
            now: now
        )
    }
}
