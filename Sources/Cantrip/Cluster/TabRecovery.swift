import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// A device that runs tabs was lost (design sections 9.4 to 9.6): after a grace period its working tabs go
/// on here, from the last copy it sent. An idle one waits for its device, unless the user asks for it.
/// The kernel raises the tab's epoch first, so the old device is refused when it comes back.
extension TabMoves {
    /// With every change of who is connected, and at the start: a device can be gone since before then.
    func watchLost() {
        let devices = Set(TabPlacements.allAway.values.map(\.deviceID))
        for (device, task) in lost where relay.isOnline(device) || !devices.contains(device) {
            task.cancel()
            lost[device] = nil
        }
        for device in devices where !relay.isOnline(device) && lost[device] == nil {
            // The owner said that the last coordinator is gone.
            let grace = host.withKernel({ $0.deposedId }) == device ? 0 : graceSeconds
            lost[device] = Task { [weak self] in
                // This device's own sleep doesn't count: it couldn't have heard from anyone.
                guard (try? await Task.sleep(for: .seconds(grace), clock: .suspending)) != nil else { return } // check:allow-timer: the grace period itself
                while !Task.isCancelled, let self, !self.relay.isOnline(device), await self.takeOverWorking(device) {
                    try? await Task.sleep(for: .seconds(self.retrySeconds), clock: .suspending) // check:allow-timer: tries again while something holds this device
                }
            }
        }
    }

    /// Whether to try again later.
    private func takeOverWorking(_ device: String) async -> Bool {
        guard let me = host.withKernel({ $0.coordinatorId }) ?? nil else { return false }
        let name = host.withKernel({ $0.device(me)?.name }) ?? nil, deposed = host.withKernel({ $0.deposedId }) == device
        var again = false
        for (id, away) in TabPlacements.allAway where away.deviceID == device && !relay.isOnline(device) {
            let ship = TabShips.load(id, host: host)
            guard away.row["isStreaming"] as? Bool == true || ship?.running == true || deposed && ship != nil else { continue }
            do { try await move(id, to: me, onlyIfLost: true) } catch {
                let e = error as? ClusterError
                Log.write("cluster-recover: \(id.uuidString.prefix(8)) not taken over: \(e?.code ?? error.localizedDescription)")
                guard e?.code != "back" else { return false }
                again = again || !["no-copy", "pinned", "other-project"].contains(e?.code ?? "")
                note(id, "failed", name ?? me, e?.message ?? error.localizedDescription)
            }
        }
        return again
    }

    /// The tab is claimed and may run here; its device doesn't answer.
    func takeOver(_ id: UUID, _ at: SessionPlacement, me: String, from: String, name: String, move: String) async throws {
        let key = id.uuidString, row = TabPlacements.away(id)?.row ?? [:], began = Date()
        if let pinned = row["devicePin"] as? String { throw ClusterError(code: "pinned", message: "\(from) is offline. \(pinned)", status: 409) }
        guard let ship = TabShips.load(id, of: at, host: host) else {
            throw ClusterError(code: "no-copy", message: "\(from) is offline and this Mac has no copy of the tab's work, so it waits for \(from).", status: 409)
        }
        note(id, "moving", name, "Going on from the last copy")
        try await checkProject(id, ship.key, from: from)
        var arguments: [String: Any] = ["id": key]
        repository(ship.key, ship.remote, on: me, &arguments)
        let place = try await perform(me, me, "prepare", arguments)
        try TabShips.lay(id, ship, move: move, host: host)
        let working = row["isStreaming"] as? Bool == true
        var staged: [String: Any] = ["id": key, "move": move, "epoch": at.epoch + 1, "tab": ship.tab, "trusted": false,
                                     "lost": ["device": from, "at": Double(ship.at) / 1000, "seq": TabPlacements.seq(row) ?? 0, "missed": working && !ship.running] as [String: Any]]
        staged["work"] = ship.work
        staged["root"] = place["root"]
        staged["key"] = ship.key
        staged["known"] = known[id]
        do {
            _ = try await perform(me, me, "stage", staged)
            TabShips.at?(.takingOver, id)
            // A device that came back in this moment is the owner still; from the next line on it isn't.
            // Asked while the kernel is held: an answer that tells it the tab is still its own was written before or not at all.
            let taken: Void? = try host.withKernel { k in
                guard !relay.isOnline(at.deviceId) else { throw ClusterError(code: "back", message: "\(from) is connected again.", status: 409) }
                // Taken back meanwhile: the tab did something private that this copy doesn't know of.
                guard TabShips.load(id, host: host) == ship else { throw ClusterError(code: "changed", message: "\(from) changed this tab a moment ago, so it waits for \(from).", status: 409) }
                try k.recoverSession(key, from: at.deviceId, to: me, epoch: at.epoch, shippedAt: ship.at)
            }
            guard taken != nil else { throw ClusterHost.noCluster }
        } catch {
            _ = try? await perform(me, me, "discard", ["id": key])
            throw error
        }
        TabPlacements.setNote(id, nil)
        try await openTakenOver(id, me: me)
        Log.write("cluster-recover: \(key.prefix(8)) goes on here from \(at.deviceId)'s copy of \(Int(Date().timeIntervalSince1970) - Int(ship.at / 1000)) s ago, in \(Int(Date().timeIntervalSince(began) * 1000)) ms")
    }

    private static let kinds = ["git-push": "pushed to a Git remote", "github": "changed something on GitHub", "deploy": "deployed something", "message": "sent a message", "email": "sent an email", "tool": "used a tool that sends or changes something"]

    private func openTakenOver(_ id: UUID, me: String) async throws {
        let key = id.uuidString
        guard let (s, open) = host.withKernel({ k in (k.session(key), k.intents(key).filter { ["unknown", "known"].contains($0.state) }) }) else { return }
        let maybe = Set(open.map(\.kind)).sorted().map { Self.kinds[$0] ?? "acted outside its device" }
        _ = try await perform(me, me, "activate", ["id": key, "epoch": s.epoch, "home": true, "unsettled": maybe])
    }

    /// Tabs that arrived here and whose move was decided, but that never opened: Cantrip quit in between.
    func finishStagedHere() {
        guard let me = host.withKernel({ $0.coordinatorId }) ?? nil else { return }
        for (key, staged) in runner.state.staged {
            guard let id = UUID(uuidString: key), let s = host.withKernel({ $0.session(key) }) else { continue }
            let mine = s.deviceId == me && s.epoch == staged.epoch && !s.closed
            settle(id) { [self] in
                if mine { try await openTakenOver(id, me: me) } else { _ = try await perform(me, me, "discard", ["id": key]) }
            }
        }
    }
}
#endif
