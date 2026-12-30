import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// Before a tab acts outside its device (a push, a deploy, a message), the cluster writes down that
/// it is about to (design section 6.4, rule 4): only for the device that runs the tab now, so a lost
/// one that comes back can't act. The kernel gets a hash, never the text. When a device is lost, what
/// it began or finished since its last copy is known, and the same action asks before it runs again.
/// Without a second device nothing here runs.
enum OutsideActions {
    enum Role {
        case coordinator(ClusterHost)
        case member(ClusterMember, ClusterRunner)
    }
    private struct Open {
        var id: String, kind: String, key: String
        /// What the finished step shows: the command, or the tool's name. Never leaves this process.
        var match: String
        /// A private tab's real key, kept on this device; and whether the cluster has a record at all.
        var own: String?, recorded = true
    }

    private static let lock = NSLock()
    nonisolated(unsafe) private static var role: Role?
    nonisolated(unsafe) private static var open: [UUID: [Open]] = [:]

    /// What private tabs did again with the owner's word: it is settled, and only this device knows.
    nonisolated(unsafe) private static var settled: Set<String> = []

    /// Tabs stopped because this device left its cluster: nothing their last turn still tries gets out.
    nonisolated(unsafe) private static var fenced: Set<UUID> = []

    static func fence(_ tabs: Set<UUID>) { lock.withLock { fenced.formUnion(tabs) } }
    static func turnStarted(_ tab: UUID) { lock.withLock { if !fenced.isEmpty { fenced.remove(tab) } } }

    static var isMember: Bool { lock.withLock { if case .member = role { return true }; return false } }

    static func setRole(_ new: Role?) { lock.withLock { role = new; if new == nil { open = [:] } } }

    static func key(_ tab: UUID, _ text: String) -> String { ClusterCrypto.hashHex("\(tab.uuidString)\n\(text)") }

    /// Called last for every tool call that may run, from any thread but never while a kernel is held.
    static func gate(_ request: CantripHomeActionRequest, tab: UUID?, label: String, workdir: String, _ outcome: AgentPolicyOutcome) -> AgentPolicyOutcome {
        guard let tab else { return outcome }
        if case .deny = outcome { return outcome }
        let (current, stopped) = lock.withLock { (role, fenced.contains(tab)) }
        if stopped, CantripHomeActionPolicy.outsideAction(request, workdir: workdir) != nil {
            return .deny(reason: "This device left its cluster, and this task was stopped. Stop.", by: "Cantrip cluster")
        }
        guard let role = current else { return outcome }
        let own = TabPin.reason(tab) != nil || StateStore.shared.isRevoked(tab)
        if case .member(_, let runner) = role {
            let state = runner.state
            // What a turn still does after its tab left stops at `begin`, which finds no epoch for it.
            if state.hosted[tab.uuidString] == nil, state.left[tab.uuidString] == nil { return outcome }
        }
        guard let action = CantripHomeActionPolicy.outsideAction(request, workdir: workdir) else { return outcome }
        let real = key(tab, action.text)
        func question(_ earlier: String) -> AgentPolicyOutcome {
            let known = earlier == "known"
            Log.write("cluster-intent: \(tab.uuidString.prefix(8)) \(action.kind) may repeat one that is \(earlier); asking")
            var detail = known ? "This tab's earlier device did this after its last saved step, before it was lost." : "This tab's earlier device was lost while it did this, so it may have happened already."
            detail += " Check first; allow it only if it should happen again."
            var scope = "outside|\(real)" // Not the record's ID: an approved call comes as a new one.
            if case .ask(_, let why, let own, _, _) = outcome { detail += "\n\n" + why; scope += "|" + own } else { detail += "\n\n" + action.text.prefix(2_000) }
            return .ask(title: "\(label) wants to \(action.what) again", detail: detail, scope: scope, source: "Cantrip cluster", action: "\(action.what) again")
        }
        if own, case .coordinator(let host) = role {
            // Its tab can't be picked up elsewhere, so what it does needs no record. What a lost device did before it was private still asks.
            guard let earlier = unsettled(host.withKernel { $0.intents(tab.uuidString) } ?? [])[real], !lock.withLock({ settled.contains(real) }) else { return outcome }
            lock.withLock { if open[tab]?.contains(where: { $0.own == real }) != true { open[tab, default: []].append(Open(id: "", kind: action.kind, key: real, match: action.match, own: real, recorded: false)) } }
            return question(earlier)
        }
        // A member's private tab still asks first, or it could act after the tab went on from an older copy.
        // Not even a hash of what it does leaves the device.
        let key = own ? key(tab, UUID().uuidString) : real
        let (id, new) = lock.withLock { () -> (String, Bool) in
            if let same = open[tab]?.first(where: { $0.key == key || own && $0.kind == action.kind && $0.match == action.match }) { return (same.id, false) }
            let id = UUID().uuidString
            open[tab, default: []].append(Open(id: id, kind: action.kind, key: key, match: action.match, own: own ? real : nil))
            return (id, true)
        }
        do {
            guard let earlier = try begin(role, id: id, tab: tab, kind: action.kind, key: key, own: own ? real : nil) else { return outcome }
            return question(earlier)
        } catch {
            if new { lock.withLock { open[tab]?.removeAll { $0.id == id } } }
            let e = error as? ClusterError
            Log.write("cluster-intent: \(tab.uuidString.prefix(8)) \(action.kind) refused: \(e?.code ?? error.localizedDescription)")
            return .deny(reason: e?.code == "stale-session"
                ? "This tab runs on another device now, so nothing more may leave from here. Stop."
                : "Cantrip couldn't tell the main device about this action, so it didn't run. Do other work first, then try it again; say so in your reply if it still fails.", by: "Cantrip cluster")
        }
    }

    /// A step of the tab ended.
    static func note(_ activity: ToolActivity, tab: UUID) {
        guard activity.state != .running else { return }
        let done = lock.withLock { () -> Open? in
            guard role != nil, let index = open[tab]?.firstIndex(where: { shows(activity, $0) }) else { return nil }
            return open[tab]?.remove(at: index)
        }
        guard let done else { return }
        if activity.state == .succeeded, let own = done.own { lock.withLock { _ = settled.insert(own) } }
        guard done.recorded else { return }
        finish(done.id, tab: tab, activity.state == .succeeded ? "done" : activity.state == .failed ? "failed" : "ended")
    }

    /// The turn ended or stops here: nothing it began still runs.
    static func turnEnded(_ tab: UUID) {
        for left in lock.withLock({ role == nil ? nil : open.removeValue(forKey: tab) }) ?? [] where left.recorded { finish(left.id, tab: tab, "ended") }
    }

    private static func shows(_ a: ToolActivity, _ o: Open) -> Bool {
        [a.terminalCommand, a.input, a.toolName].contains { $0?.contains(o.match) == true }
    }

    // MARK: The record

    private static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    private static func begin(_ role: Role, id: String, tab: UUID, kind: String, key: String, own: String?) throws -> String? {
        switch role {
        case .coordinator(let host):
            guard let earlier = try host.withKernel({ k in
                try k.beginIntent(id, session: tab.uuidString, deviceId: k.coordinatorId ?? "", epoch: k.session(tab.uuidString).epoch, kind: kind, key: key, now: now())
            }) else { throw ClusterHost.noCluster }
            return earlier
        case .member(let member, let runner):
            guard let epoch = runner.state.hosted[tab.uuidString]?.epoch else { throw ClusterError(code: "stale-session", message: "This tab no longer runs on this device.", status: 409) }
            let answer = try wait { try await send(member, ["op": "begin", "id": id, "session": tab.uuidString, "epoch": epoch, "kind": kind, "key": key, "private": own != nil], timeout: 10) }
            // The main device says what is unsettled; whether this is one of them is found out here.
            if let own { return lock.withLock { settled.contains(own) } ? nil : (answer["unsettled"] as? [String: String])?[own] }
            return answer["earlier"] as? String
        }
    }

    /// What may have happened already, by its hash.
    private static func unsettled(_ all: [SessionIntent]) -> [String: String] {
        all.reduce(into: [:]) { if $1.state == "unknown" || $1.state == "known" && $0[$1.key] == nil { $0[$1.key] = $1.state } }
    }

    private static func finish(_ id: String, tab: UUID, _ state: String) {
        guard let role = lock.withLock({ role }) else { return }
        switch role {
        case .coordinator(let host):
            _ = host.withKernel { k in try? k.finishIntent(id, session: tab.uuidString, deviceId: k.coordinatorId ?? "", state: state, now: now()) }
        case .member(let member, _):
            Task.detached(priority: .utility) {
                for attempt in 0..<6 {
                    do { _ = try await send(member, ["op": "finish", "id": id, "session": tab.uuidString, "state": state], timeout: 10); return } catch let e as ClusterError where e.status < 500 { return } catch {
                        try? await Task.sleep(for: .seconds(1 << attempt)) // check:allow-timer: bounded retry; unheard, the action counts as unknown should this device be lost
                    }
                }
            }
        }
    }

    private static func send(_ member: ClusterMember, _ body: [String: Any], timeout: TimeInterval) async throws -> [String: Any] {
        guard let m = member.membership else { throw ClusterError(code: "not-member", message: "This device left the cluster.") }
        let reply = try await member.request(m.address, "POST", "/cluster/v1/relay/intent", body: try JSONSerialization.data(withJSONObject: body), signedAs: m.deviceId, timeout: timeout)
        guard reply.status == 200 else { throw ClusterError(code: reply.json["code"] as? String ?? "failed", message: reply.json["error"] as? String ?? "", status: reply.status) }
        return reply.json
    }

    /// The gate is asked synchronously, on its backend's own queue.
    private static func wait(_ body: @escaping @Sendable () async throws -> [String: Any]) throws -> [String: Any] {
        final class Box: @unchecked Sendable { var result: Result<[String: Any], Error> = .failure(ClusterError(code: "offline", message: "No answer.", status: 503)) }
        let box = Box(), done = DispatchSemaphore(value: 0)
        Task.detached(priority: .userInitiated) {
            do { box.result = .success(try await body()) } catch { box.result = .failure(error) }
            done.signal()
        }
        done.wait()
        return try box.result.get()
    }

    /// `POST /cluster/v1/relay/intent`, from the member that runs the tab.
    static func handle(_ k: ClusterKernel, device: String, _ json: [String: Any], now: Int64) throws -> [String: Any] {
        guard let id = json["id"] as? String, let session = json["session"] as? String else { throw ClusterError(code: "bad-request", message: "Malformed action record.") }
        if json["op"] as? String == "finish" {
            try k.finishIntent(id, session: session, deviceId: device, state: json["state"] as? String ?? "", now: now)
            return [:]
        }
        guard let epoch = json["epoch"] as? Int, let kind = json["kind"] as? String, let key = json["key"] as? String else { throw ClusterError(code: "bad-request", message: "Malformed action record.") }
        let earlier = try k.beginIntent(id, session: session, deviceId: device, epoch: epoch, kind: kind, key: key, now: now)
        if json["private"] as? Bool == true { return ["unsettled": unsettled(k.intents(session))] }
        return earlier.map { ["earlier": $0] } ?? [:]
    }
}
#else
enum OutsideActions {
    static func gate(_ request: CantripHomeActionRequest, tab: UUID?, label: String, workdir: String, _ outcome: AgentPolicyOutcome) -> AgentPolicyOutcome { outcome }
    static func note(_ activity: ToolActivity, tab: UUID) {}
    static func turnStarted(_ tab: UUID) {}
    static func turnEnded(_ tab: UUID) {}
}
#endif
