import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// Automatic placement (design section 7.2): the first message of a new tab in a Git project decides which
/// device runs it. Off until the owner turns it on. What the user didn't start (Home's handoffs, child
/// tabs) and what belongs to this device stays; if the move fails, the tab simply runs here.
@MainActor
enum AutoPlacement {
    /// Memory a device must have free to be given a tab nobody chose it for.
    static let minFreeRamGB = 2.0
    /// Nobody asked for this move, so the first message waits only this long for the other device to get ready.
    static var patienceSeconds = 60.0

    /// Queues the message, which goes with the tab, and starts choosing. False: this message runs here as always.
    static func takes(_ s: ChatSession, _ prompt: String, _ replyTo: MessageReplyReference?) -> Bool {
        guard ClusterSettings.isCoordinatorSharing(), ClusterSettings.host.withKernel({ $0.autoPlace }) == true else { return false }
        guard !s.isStreaming, !s.childMergeHold, s.queued.isEmpty, !s.messages.contains(where: { $0.role == .user || $0.role == .assistant }),
              TabPin.quick(s) == nil, !prompt.hasPrefix("!"), !prompt.hasPrefix("/"), !hasContextOfThisMac(s), !needsPlace(s, prompt),
              MonitoredBackend(kind: s.effectiveBackendKind) != nil else { return false }
        let id = s.id
        s.childMergeHold = true
        TabPlacements.setPlacing(id, true)
        s.submit(prompt, interrupt: false, inject: false, includesAmbientContext: false, replyTo: replyTo)
        Task {
            await TabMoves.shared.placeNew(s)
            TabPlacements.setPlacing(id, false)
            // It stays: nothing had taken the tab yet, or the move put it back.
            if TabMoves.shared.runner.manager()?.sessions.contains(where: { $0 === s }) == true {
                _ = try? await ClusterRunner.shared.perform("release", ["id": id.uuidString])
                RemoteControlServer.notifySessionMutated(s)
            }
        }
        return true
    }

    /// Selected text, files and screenshots are this Mac's.
    private static func hasContextOfThisMac(_ s: ChatSession) -> Bool {
        s.selectionContext != nil || !s.attachments.isEmpty || AppSettings.shared.attachScreen
    }

    /// The sender's place is kept in memory here only.
    private static func needsPlace(_ s: ChatSession, _ prompt: String) -> Bool {
        s.clientMessages[prompt]?.message.location != nil
            && (RemoteClientContextNote.asksNearby(prompt) || prompt.range(of: #"\b(weather|forecast|temperature|rain|snow|time is it)"#, options: [.regularExpression, .caseInsensitive]) != nil)
    }
}

extension TabMoves {
    /// Where a new tab runs best, or nil for here.
    func bestDevice(workdir: String, backend: String?) async -> String? {
        let names = relay.protected(), check = runner.runningProcess
        let (running, key) = await Task.detached { (check(names), ClusterWorkspace.root(of: workdir).flatMap(ClusterWorkspace.identity)?.key) }.value
        guard let key else { return nil }
        var working: [String: Int] = [:]
        for away in TabPlacements.allAway.values where away.row["isStreaming"] as? Bool == true { working[away.deviceID, default: 0] += 1 }
        return host.withKernel { k -> String? in
            let me = k.coordinatorId ?? ""
            working[me] = runner.manager()?.sessions.filter(\.isStreaming).count ?? 0
            let devices = k.placementView().filter { $0.id == me || relay.isOnline($0.id) }.map { d -> PlacementDevice in
                var d = d
                // A device with more turns than slots is the last choice, not out of the question.
                if d.slotsFree > 0 { d.slotsFree = max(1, d.slotsFree - (working[d.id] ?? 0)) }
                return d
            }
            let unit = WorkUnit(kind: .session, requires: [Self.capability], backend: backend, minFreeRamGB: AutoPlacement.minFreeRamGB, near: [me] + k.repository(key).paths.keys)
            let best = ClusterPlacement.place(devices, unit, exclusive: exclusive(k, running: running))
            return best == me ? nil : best
        } ?? nil
    }

    func placeNew(_ s: ChatSession) async {
        let id = s.id
        guard let target = await bestDevice(workdir: s.workdir, backend: MonitoredBackend(kind: s.effectiveBackendKind)?.rawValue) else { return }
        do {
            try await move(id, to: target, patience: AutoPlacement.patienceSeconds)
            Log.write("cluster-place: new tab \(id.uuidString.prefix(8)) runs on \(target)")
        } catch {
            Log.write("cluster-place: new tab \(id.uuidString.prefix(8)) stays here: \((error as? ClusterError)?.code ?? error.localizedDescription)")
            TabPlacements.setNote(id, nil)
            publish(id)
        }
    }
}
#else
@MainActor
enum AutoPlacement { static func takes(_ s: ChatSession, _ prompt: String, _ replyTo: MessageReplyReference?) -> Bool { false } }
#endif
