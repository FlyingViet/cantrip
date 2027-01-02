import CryptoKit
import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// Surfaces pending signed `ClusterSettings.share()` bundle/setting diffs as a host-only
/// ActionBroker card in Cantrip Home so the owner sees a clear diff (including `mcp.servers`
/// entries moving to `head: true`) and can approve with Touch ID / Face ID without auto-signing.
enum ClusterShareApproval {
    struct BoundShare: Equatable, Sendable {
        let items: [(key: String, value: String)]
        let fingerprint: String

        static func == (lhs: BoundShare, rhs: BoundShare) -> Bool {
            lhs.fingerprint == rhs.fingerprint
                && lhs.items.count == rhs.items.count
                && zip(lhs.items, rhs.items).allSatisfy { $0.key == $1.key && $0.value == $1.value }
        }

        init(items: [(key: String, value: String)]) {
            let sorted = items.sorted { $0.key < $1.key }
            self.items = sorted
            self.fingerprint = Self.computeFingerprint(sorted)
        }

        init?(_ payload: ActionBrokerPayload) {
            guard let args = payload.args,
                  let rawKeys = args["keys"],
                  let fp = args["fingerprint"], fp.count == 64 else { return nil }
            let keys = rawKeys.split(separator: ",").map(String.init).filter { !$0.isEmpty }
            guard !keys.isEmpty, keys == keys.sorted(), Set(keys).count == keys.count else { return nil }
            var pairs: [(key: String, value: String)] = []
            pairs.reserveCapacity(keys.count)
            for key in keys {
                guard let value = args["item.\(key)"], !value.isEmpty else { return nil }
                pairs.append((key, value))
            }
            guard Self.computeFingerprint(pairs) == fp else { return nil }
            self.items = pairs
            self.fingerprint = fp
        }

        var arguments: [String: String] {
            var out: [String: String] = [
                "keys": items.map(\.key).joined(separator: ","),
                "fingerprint": fingerprint,
            ]
            for (key, value) in items {
                out["item.\(key)"] = value
            }
            return out
        }

        static func computeFingerprint(_ sortedItems: [(key: String, value: String)]) -> String {
            var hasher = SHA256()
            hasher.update(data: Data("cantrip.cluster-share.v1\n".utf8))
            for (key, value) in sortedItems {
                hasher.update(data: Data("\(key)=\(value)\n".utf8))
            }
            return hasher.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    struct Summary: Equatable, Sendable {
        let title: String
        let targetSummary: String
        let subject: String
        let body: String
        let bound: BoundShare
    }

    static func summarize(_ items: [ClusterShareItem], kernel: ClusterKernel) -> Summary {
        let rows = Dictionary(kernel.settingRows().map { ($0.key, $0) }, uniquingKeysWith: { $1 })
        let sortedItems = items.sorted { $0.key < $1.key }
        let labels = sortedItems.map(\.label)
        let target = labels.joined(separator: ", ")
        let title = labels.count == 1 ? "Share updated \(labels[0])" : "Share updated cluster settings"
        let subject = labels.count == 1
            ? "\(labels[0]) changed on this Mac and is ready to sign and share with all devices."
            : "\(labels.count) signed settings changed on this Mac (\(target)) and are ready to share with all devices."

        var lines: [String] = []
        for item in sortedItems {
            if item.key == ClusterBundles.mcpKey {
                lines.append(contentsOf: describeMCPChange(item: item, previousRow: rows[item.key], kernel: kernel))
            } else if [ClusterBundles.policyKey, ClusterBundles.skillsKey, ClusterBundles.servicesKey].contains(item.key) {
                let verb = rows[item.key] == nil ? "ready to share" : "updated"
                lines.append("• \(item.label): \(verb) (\(item.value.prefix(12)))")
            } else {
                lines.append("• \(item.label): \(formatSettingValue(item.value))")
            }
        }

        let body = GatesApproval.visible(lines.joined(separator: "\n"))
        let bound = BoundShare(items: sortedItems.map { ($0.key, $0.value) })
        return Summary(title: title, targetSummary: target, subject: subject, body: body, bound: bound)
    }

    private static func describeMCPChange(
        item: ClusterShareItem,
        previousRow: ClusterSettingRow?,
        kernel: ClusterKernel
    ) -> [String] {
        let oldDefs = previousRow
            .flatMap { kernel.blob($0.value) }
            .flatMap(ClusterBundles.object) ?? [:]
        let newDefs = kernel.blob(item.value)
            .flatMap(ClusterBundles.object) ?? [:]

        let oldNames = Set(oldDefs.keys)
        let newNames = Set(newDefs.keys)

        var upgradedToHead: [String] = []
        var updatedOther: [String] = []
        for name in oldNames.intersection(newNames).sorted() {
            let oldEntry = oldDefs[name] as? [String: Any]
            let newEntry = newDefs[name] as? [String: Any]
            let wasHead = (oldEntry?["head"] as? Bool) == true
            let isHead = (newEntry?["head"] as? Bool) == true
            if !wasHead && isHead {
                upgradedToHead.append(name)
            } else if ClusterBundles.text(oldEntry ?? [:]) != ClusterBundles.text(newEntry ?? [:]) {
                updatedOther.append(name)
            }
        }
        let added = newNames.subtracting(oldNames).sorted()
        let removed = oldNames.subtracting(newNames).sorted()

        var lines: [String] = []
        if !upgradedToHead.isEmpty {
            let countLabel = upgradedToHead.count == 1 ? "1 server" : "\(upgradedToHead.count) servers"
            lines.append("• Tool servers (\(item.value.prefix(12))): \(countLabel) now hosted on this Mac (\(upgradedToHead.joined(separator: ", "))) — clears per-device sign-in warnings on other devices.")
        }
        if !added.isEmpty {
            lines.append("• Tool servers added: \(added.joined(separator: ", "))")
        }
        if !removed.isEmpty {
            lines.append("• Tool servers removed: \(removed.joined(separator: ", "))")
        }
        if !updatedOther.isEmpty {
            lines.append("• Tool servers updated: \(updatedOther.joined(separator: ", "))")
        }
        if lines.isEmpty {
            let verb = previousRow == nil ? "ready to share" : "updated"
            lines.append("• Tool servers: \(verb) (\(item.value.prefix(12)))")
        }
        return lines
    }

    private static func formatSettingValue(_ raw: String) -> String {
        guard raw.count >= 2, raw.dropFirst().first == ":" else { return raw }
        let rest = String(raw.dropFirst(2))
        switch raw.first {
        case "b": return rest == "true" ? "On" : "Off"
        case "i", "d", "s": return rest
        default: return raw
        }
    }

    /// Verifies that every item bound into the card still matches live `ClusterSettings.share()`
    /// (or is already signed at that exact value). Throws 409 and refreshes cards on drift so the
    /// owner is never prompted for Touch ID on a stale card and unreviewed bundles are never signed.
    @MainActor
    static func verifyNoDrift(_ payload: ActionBrokerPayload) throws {
        guard let bound = BoundShare(payload) else {
            throw ActionBrokerError(422, "Cluster share card payload is invalid or incomplete.")
        }
        guard ClusterSettings.membership == nil, ClusterSettings.host.hasCluster else {
            throw ActionBrokerError(409, "This Mac no longer coordinates a cluster. Nothing was shared.")
        }
        ClusterSettings.forgetBundles()
        let liveItems = ClusterSettings.share()
        let liveByKey = Dictionary(liveItems.map { ($0.key, $0) }, uniquingKeysWith: { $1 })
        let drifted: Bool = ClusterSettings.host.withKernel { k in
            guard k.coordinatorId != nil else { return true }
            let rows = Dictionary(k.settingRows().map { ($0.key, $0) }, uniquingKeysWith: { $1 })
            for (key, expectedValue) in bound.items {
                if let existing = rows[key],
                   existing.value == expectedValue,
                   k.refusedSignedSettings([(existing.key, existing.value, existing.revision, existing.signerId, existing.signature)]).isEmpty {
                    continue
                }
                guard let live = liveByKey[key], live.value == expectedValue else {
                    return true
                }
            }
            return false
        } ?? true
        if drifted {
            ClusterShareApprovalCards.shared.sync()
            throw ActionBrokerError(409, "Pending cluster settings changed since this card was shown. Review the updated card before approving.")
        }
    }

    /// Runs ONLY from `ActionBroker.approve` after biometric/owner proof (`Touch ID`/Mac password
    /// or `Face ID` + App Attest). Validates every bound item against live `ClusterSettings.share()`
    /// before signing with the coordinator key so drifted settings are never signed silently.
    @MainActor
    static func approve(_ payload: ActionBrokerPayload) async throws -> ActionBrokerExecutionReceipt {
        guard let bound = BoundShare(payload) else {
            throw ActionBrokerError(422, "Cluster share card payload is invalid or incomplete.")
        }
        guard ClusterSettings.membership == nil, ClusterSettings.host.hasCluster else {
            throw ActionBrokerError(409, "This Mac no longer coordinates a cluster. Nothing was shared.")
        }

        ClusterSettings.forgetBundles()
        let liveItems = ClusterSettings.share()
        let liveByKey = Dictionary(liveItems.map { ($0.key, $0) }, uniquingKeysWith: { $1 })

        enum ApplyOutcome {
            case notCoordinator
            case drifted
            case alreadyShared(Int)
            case conflict(String)
            case applied(revision: Int, keys: [String])
        }

        let outcome: ApplyOutcome = try ClusterSettings.host.withKernel { k -> ApplyOutcome in
            guard let me = k.coordinatorId else { return .notCoordinator }
            let rows = Dictionary(k.settingRows().map { ($0.key, $0) }, uniquingKeysWith: { $1 })
            let baseRevision = k.settingsRevision
            var selected: [ClusterShareItem] = []
            for (key, expectedValue) in bound.items {
                if let existing = rows[key],
                   existing.value == expectedValue,
                   k.refusedSignedSettings([(existing.key, existing.value, existing.revision, existing.signerId, existing.signature)]).isEmpty {
                    continue
                }
                guard let live = liveByKey[key], live.value == expectedValue else {
                    return .drifted
                }
                selected.append(ClusterShareItem(
                    key: live.key,
                    label: live.label,
                    value: live.value,
                    revision: baseRevision + 1 + selected.count
                ))
            }
            guard !selected.isEmpty else { return .alreadyShared(baseRevision) }

            for item in selected {
                let expectedBase = item.revision - 1
                guard k.settingsRevision == expectedBase else {
                    return .conflict("Settings changed concurrently before signing completed. Review the updated card and try again.")
                }
                let text = try ClusterText.setting(key: item.key, value: item.value, revision: item.revision, signerId: me)
                let signature = try ClusterSettings.host.sign(text)
                _ = try k.setClusterSetting(item.key, value: item.value, baseRevision: expectedBase, signerId: me, signature: signature)
            }

            let expectedFinalRevision = baseRevision + selected.count
            let updatedRows = Dictionary(k.settingRows().map { ($0.key, $0) }, uniquingKeysWith: { $1 })
            let verifiedAll = k.settingsRevision == expectedFinalRevision && selected.allSatisfy { item in
                guard let row = updatedRows[item.key], row.value == item.value else { return false }
                return k.refusedSignedSettings([(row.key, row.value, row.revision, row.signerId, row.signature)]).isEmpty
            }
            guard verifiedAll else {
                return .conflict("Settings could not be verified at the expected revision after signing. Review the updated card and try again.")
            }
            try? k.pruneBlobs(keep: selected.map(\.value))
            return .applied(revision: k.settingsRevision, keys: selected.map(\.key))
        } ?? .notCoordinator

        switch outcome {
        case .notCoordinator:
            throw ActionBrokerError(409, "This Mac doesn't coordinate a cluster. Nothing was shared.")
        case .drifted:
            DispatchQueue.main.async { MainActor.assumeIsolated { ClusterShareApprovalCards.shared.sync() } }
            throw ActionBrokerError(409, "Pending cluster settings changed since this card was shown. Review the updated card before approving.")
        case .conflict(let message):
            DispatchQueue.main.async { MainActor.assumeIsolated { ClusterShareApprovalCards.shared.sync() } }
            throw ActionBrokerError(409, message)
        case .alreadyShared(let revision):
            return ActionBrokerExecutionReceipt(detail: "Already shared with all devices.", reference: "rev \(revision)")
        case .applied(let after, let keys):
            ClusterSettings.sealCredentials()
            let sharedKeys = keys.joined(separator: ", ")
            Log.write("cluster: the owner approved sharing \(sharedKeys) on its card (rev \(after))")
            ClusterSettings.refresh()
            return ActionBrokerExecutionReceipt(detail: "Shared with all devices.", reference: "rev \(after)")
        }
    }
}

/// Keeps at most one open ActionBroker card in Cantrip Home for pending signed cluster settings.
@MainActor
final class ClusterShareApprovalCards {
    static let shared = ClusterShareApprovalCards()
    static let replaced = "Newer cluster setting changes replaced this card."
    static let alreadyShared = "Already shared with all devices."

    private var home: () -> ChatSession? = { nil }
    private var dismissedFingerprints: Set<String> = []
    private var syncing = false

    func attach(home: @escaping () -> ChatSession?) {
        self.home = home
    }

    func resetForTesting() {
        dismissedFingerprints.removeAll()
        syncing = false
    }

    func declined(_ card: ActionBrokerCard) {
        if let bound = ClusterShareApproval.BoundShare(card.payload) {
            dismissedFingerprints.insert(bound.fingerprint)
        }
    }

    private func isDismissed(_ fingerprint: String, in broker: ActionBroker) -> Bool {
        if dismissedFingerprints.contains(fingerprint) { return true }
        return broker.cards.values.contains { card in
            guard card.kind == .clusterShare,
                  card.state == .cancelled,
                  ![Self.replaced, Self.alreadyShared].contains(card.detail),
                  let bound = ClusterShareApproval.BoundShare(card.payload) else { return false }
            return bound.fingerprint == fingerprint
        }
    }

    func sync(broker: ActionBroker? = nil) {
        let broker = broker ?? .shared
        guard !syncing else { return }
        syncing = true
        defer { syncing = false }

        let open = broker.cards.values.filter { $0.kind == .clusterShare && $0.isOpen }
        guard ClusterSettings.membership == nil, ClusterSettings.isCoordinatorSharing() else {
            for card in open {
                _ = try? broker.cancel(id: card.id, actor: "host", detail: Self.alreadyShared)
            }
            return
        }

        let pending = ClusterSettings.share()
        guard !pending.isEmpty else {
            for card in open {
                _ = try? broker.cancel(id: card.id, actor: "host", detail: Self.alreadyShared)
            }
            return
        }

        guard let summary = ClusterSettings.host.withKernel({ ClusterShareApproval.summarize(pending, kernel: $0) }) else {
            return
        }

        let fingerprint = summary.bound.fingerprint
        if open.contains(where: { card in
            card.expiresAt > broker.now() && ClusterShareApproval.BoundShare(card.payload)?.fingerprint == fingerprint
        }) {
            return
        }

        if isDismissed(fingerprint, in: broker) {
            for card in open {
                _ = try? broker.cancel(id: card.id, actor: "host", detail: Self.replaced)
            }
            return
        }

        guard let homeSession = home() else { return }
        for card in open {
            _ = try? broker.cancel(id: card.id, actor: "host", detail: Self.replaced)
        }

        var payload = ActionBrokerPayload(subject: summary.subject, body: summary.body)
        payload.title = summary.targetSummary
        payload.args = summary.bound.arguments
        do {
            try broker.propose(
                ActionBrokerProposal(kind: .clusterShare, title: summary.title, payload: payload, expiresInMinutes: nil),
                attachTo: homeSession,
                fromHost: true
            )
            if !homeSession.isStreaming { homeSession.persistTranscript() }
            Log.write("cluster: asked the owner to approve sharing \(summary.targetSummary) (\(fingerprint.prefix(12)))")
        } catch {
            Log.write("cluster: couldn't raise share approval card: \(error.localizedDescription)")
        }
    }
}
#else
enum ClusterShareApproval {
    struct BoundShare: Equatable, Sendable {
        init?(_ payload: ActionBrokerPayload) { nil }
    }

    @MainActor
    static func verifyNoDrift(_ payload: ActionBrokerPayload) throws {
        throw ActionBrokerError(404, "Cluster sharing isn't available in this build.")
    }

    @MainActor
    static func approve(_ payload: ActionBrokerPayload) async throws -> ActionBrokerExecutionReceipt {
        throw ActionBrokerError(404, "Cluster sharing isn't available in this build.")
    }
}

@MainActor
final class ClusterShareApprovalCards {
    static let shared = ClusterShareApprovalCards()
    func attach(home: @escaping () -> ChatSession?) {}
    func declined(_ card: ActionBrokerCard) {}
    func sync(broker: ActionBroker? = nil) {}
}
#endif
