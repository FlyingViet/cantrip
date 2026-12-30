#if canImport(CantripCluster)
import CantripCluster
import Foundation
import Network

/// The main device's side of local adoption (design sections 10.2 and 19.4): what *Find a Device to
/// Adopt* found, and one Adopt with the owner's approval. Nothing runs between two requests.
@MainActor
final class ClusterAdoptionHost {
    static let shared = ClusterAdoptionHost()

    struct Found { var id: String; var offer: AdoptionOffer; var endpoint: NWEndpoint; var seen: Int64 }
    private var found: [Found] = []
    private var finding: Task<Void, Never>?
    private var adopting: Set<String> = []
    /// A device that stopped answering leaves the list.
    static let keepMs: Int64 = 60_000
    static let browseSeconds = 3.0

    /// This Mac's encrypted address, where a member reaches it. Tests replace it.
    var address: () async -> String? = {
        let port = AppSettings.shared.remoteControlPort
        return await Task.detached(priority: .userInitiated) { Tailscale.serveURL(forPort: port) }.value
    }

    /// Checks what a phone says about itself, and tells the owner on this Mac what it did. Tests replace both.
    var attest = AppAttest()
    var notify: (String, String) -> Void = { MacNotices.post(MacNotice(id: "cluster-phone-\(UUID().uuidString)", title: $0, body: $1)) }
    var challenges = PhoneChallenges()

    private var host: ClusterHost { ClusterSettings.host }

    private func current() -> [Found] {
        let at = ClusterSettings.now()
        found.removeAll { at - $0.seen > Self.keepMs || at >= $0.offer.expiresAt }
        return found
    }

    func reset() { (found, challenges) = ([], PhoneChallenges()) }

    // MARK: Settings

    /// Nil while there's nothing found or offered, so a single device's revision stays what it was.
    func stamp() -> String? {
        var parts = current().map(\.id)
        if let offering = AdoptionScreen.shared.offering { parts.append("\(offering)|\(AdoptionScreen.shared.sentTo ?? "")") }
        return parts.isEmpty ? nil : ClusterCrypto.hashHex(parts.joined(separator: ","))
    }

    func section(local: Bool) -> [String: Any] {
        let clustered = ClusterSettings.coordinates
        // Before there's a cluster the approval still says what goes with it; the versions come with the cluster.
        let also = host.hasCluster ? ClusterSettings.share() : Self.sharedLater
        let devices = current()
        return ClusterDevicesPage.adoptionSection(AdoptionView(
            local: local, alone: ClusterSettings.membership == nil && !host.hasCluster, allowed: ClusterAdoptable(folder: host.folder).allowed,
            clustered: clustered, host: SettingsManifest.displayName, also: devices.isEmpty ? [] : also,
            found: devices.map { .init(id: $0.id, offer: $0.offer) },
            offering: AdoptionScreen.shared.offering, sentTo: AdoptionScreen.shared.sentTo))
    }

    /// The one section a single device has: everything else stays exactly as before (`single-device-settings-parity`).
    func addSection(_ manifest: [String: Any], local: Bool) -> [String: Any] {
        guard var pages = manifest["pages"] as? [[String: Any]], let i = pages.firstIndex(where: { $0["id"] as? String == "macs" }),
              let sections = pages[i]["sections"] as? [[String: Any]] else { return manifest }
        var section = section(local: local)
        section["scopeLabel"] = nil
        pages[i]["sections"] = sections + [section]
        return manifest.merging(["pages": pages]) { $1 }
    }

    /// What `ClusterSettings.share` will offer once there's a cluster, by name.
    private static let sharedLater: [ClusterShareItem] =
        [ClusterBundles.policyKey, ClusterBundles.mcpKey, ClusterBundles.skillsKey].map { ClusterShareItem(key: $0, label: ClusterBundles.labels[$0]!, value: "", revision: 0) }
        + ClusterSettingScope.keys(.clusterSigned).map { ClusterShareItem(key: $0, label: ClusterSettings.signedLabels[$0] ?? $0, value: "", revision: 0) }

    // MARK: Actions

    /// Nil when it isn't an adoption action.
    func perform(_ action: String, _ json: [String: Any], _ s: AppSettings, local: Bool) async throws -> [String: Any]? {
        let isAdopt = action.hasPrefix("cluster.adopt.")
        let enrollsFirst = action == "cluster.enroll" && !host.hasCluster && ClusterSettings.membership == nil
        let attests = action == "cluster.enroll" && json["attestation"] != nil
        guard isAdopt || enrollsFirst || attests || action == "cluster.challenge" || action == "cluster.find" || action == "cluster.look" || action.hasPrefix("cluster.adoptable.") else { return nil }
        do {
            if let m = ClusterSettings.membership { throw SettingsManifestError(status: 409, message: "Add devices on \(m.coordinatorName).") }
            // The next four are for a phone on any network: what it proves about itself counts, not where it is.
            if action == "cluster.challenge" {
                return ["nonce": challenges.issue(ClusterSettings.now()), "host": try host.deviceKey().publicKey]
            }
            if action == "cluster.adoptable.stop" {
                guard AdoptionScreen.shared.state != .joining else { throw ClusterAdoption.error("busy") }
                AdoptionScreen.shared.close()
                Log.write("cluster: stopped showing Ready to adopt")
                return ["message": "This device no longer offers itself."]
            }
            if action == "cluster.adoptable.code" { return try sendCode(json) }
            if attests { return try enroll(json, s) }
            if action.hasPrefix("cluster.adoptable.") {
                guard local else { throw SettingsManifestError(status: 403, message: "Do this on \(SettingsManifest.displayName).") }
                return try await screen(action)
            }
            if enrollsFirst {
                try notOffering()
                // The phone's request waits in the cluster this founds; the owner still confirms it on this Mac.
                _ = try host.foundIfNeeded(now: ClusterSettings.now())
                return nil
            }
            if action == "cluster.find" || action == "cluster.look" {
                guard await address() != nil else { throw Self.noAddress }
                // An open Devices page looks by itself. It isn't kept waiting: what's found changes the revision.
                if action == "cluster.look" {
                    Task { await find() }
                    return [:]
                }
                await find()
                let n = current().count
                return ["message": n == 0 ? "No device on this network shows Ready to adopt." : n == 1 ? "Found 1 device." : "Found \(n) devices."]
            }
            let id = String(action.dropFirst("cluster.adopt.".count))
            guard adopting.insert(id).inserted else { throw ClusterAdoption.error("busy") }
            defer { adopting.remove(id) }
            return try await adopt(id, ClusterSettings.Approval(json["approval"]), s, local: local)
        } catch { throw ClusterSettings.failure(error) }
    }

    // MARK: A phone that proves itself (design section 10.2, "Approving from anywhere")

    /// Founding a cluster would end an offer the owner is in the middle of.
    private func notOffering() throws {
        guard !host.hasCluster, ["ready", "joining"].contains(AdoptionScreen.shared.offering) else { return }
        throw SettingsManifestError(status: 409, message: "This device is ready to be adopted by another one. Stop that first, then set up approving here.")
    }

    /// The challenge is used up first, whatever follows. A failed proof is refused, never treated as no proof.
    func proven(_ json: [String: Any], _ text: (_ host: String, _ nonce: String) throws -> String) throws -> String {
        guard let given = PhoneAttestation(json["attestation"]) else {
            throw SettingsManifestError(status: 403, message: "Use Cantrip on your iPhone, or do this on \(SettingsManifest.displayName).")
        }
        let at = ClusterSettings.now()
        do {
            try challenges.take(given.nonce, at)
            let text = try text(try host.deviceKey().publicKey, given.nonce)
            try attest.check(given, text: text, now: at)
            return text
        } catch {
            Log.write("cluster: refused a phone (\((error as? ClusterError)?.code ?? "error"))")
            throw error
        }
    }

    private func enroll(_ json: [String: Any], _ s: AppSettings) throws -> [String: Any] {
        guard let who = json["approver"] as? [String: Any], let id = who["id"] as? String, let key = who["publicKey"] as? String,
              let name = who["name"] as? String, let signature = who["signature"] as? String else {
            throw SettingsManifestError(status: 422, message: "Update Cantrip on this device to approve with it.")
        }
        let text = try proven(json) { try ClusterText.phoneEnroll(host: $0, nonce: $1, id: id, name: name, publicKey: key) }
        guard ClusterCrypto.isClientKey(key), ClusterCrypto.verify(text, signature: signature, publicKey: key) else {
            throw ClusterError(code: "bad-signature", message: "That request does not verify, so nothing changed.", status: 403)
        }
        try notOffering()
        _ = try host.foundIfNeeded(now: ClusterSettings.now())
        guard let (request, approves) = try host.withKernel({ k in
            try k.enrollAttested(id: id, name: name, publicKey: key, now: ClusterSettings.now()) { try host.sign($0) }
        }) else { throw ClusterHost.noCluster }
        ClusterSettings.refresh(s)
        guard approves else { return ["message": ClusterSettings.waiting(request)] }
        Log.write("cluster: \(request.id) may approve, the first phone here, confirmed by Apple")
        notify("\(request.name) can approve now", "It approves for your devices from anywhere. If that wasn't you, stop it in Settings › Devices.")
        return ["message": "\(request.name) can approve now.", "approves": true]
    }

    private func sendCode(_ json: [String: Any]) throws -> [String: Any] {
        let name = ClusterKernel.plainName(json["name"] as? String ?? ""), key = json["key"] as? String ?? ""
        let text = try proven(json) { try ClusterText.phoneCode(host: $0, nonce: $1, name: json["name"] as? String ?? "", key: key) }
        guard ClusterCrypto.isClientKey(key) else { throw ClusterError(code: "bad-key", message: "Malformed key.") }
        let phone = name.isEmpty ? "an iPhone" : name
        let (code, expiresAt) = try AdoptionScreen.shared.open(forPhone: phone)
        let sealed = try SealedAdoptionCode(code: code, expiresAt: expiresAt, text: text, phoneKey: key) { try host.sign($0) }
        Log.write("cluster: sent the adoption code to \(phone)")
        notify("Code sent to \(phone)", "It lets another device on this network adopt this one. If that wasn't you, choose Stop Offering This Device in Settings › Devices.")
        return ["sealed": sealed.json]
    }

    static let noAddress = SettingsManifestError(status: 409, message: "Other devices can't reach this one yet. Turn on Tailscale Serve for Cantrip here first (Settings › Devices).")

    private func screen(_ action: String) async throws -> [String: Any] {
        switch action {
        case "cluster.adoptable.show":
            try await AdoptionScreen.shared.open()
            AdoptionWindow.show()
            return ["message": "The code is on this device's screen."]
        case "cluster.adoptable.on", "cluster.adoptable.off":
            let on = action.hasSuffix(".on")
            if on, await !ClusterSettings.confirmOwner("let another device adopt this Mac") {
                throw SettingsManifestError(status: 403, message: "Not confirmed, so nothing changed.")
            }
            try ClusterAdoptable(folder: host.folder).set(on)
            if !on { AdoptionScreen.shared.close() }
            return ["message": on ? "This device can be adopted from its own screen." : "This device can't be adopted."]
        default: throw SettingsManifestError(status: 422, message: "There's no action \(action).")
        }
    }

    /// Two pages asking at once share one look around.
    private func find() async {
        if let finding { return await finding.value }
        let task = Task { @MainActor in
            let results = await AdoptionFinder.find(seconds: Self.browseSeconds)
            let at = ClusterSettings.now(), own = AdoptionScreen.shared.publicKey
            for r in results where r.offer.publicKey != own {
                // The same code keeps its ID, so an open approval stays valid across another look.
                let id = self.found.first { $0.offer == r.offer }?.id ?? UUID().uuidString.lowercased()
                self.found.removeAll { $0.offer.publicKey == r.offer.publicKey }
                self.found.append(Found(id: id, offer: r.offer, endpoint: r.endpoint, seen: at))
            }
        }
        finding = task
        await task.value
        finding = nil
    }

    private func adopt(_ id: String, _ given: ClusterSettings.Approval, _ s: AppSettings, local: Bool) async throws -> [String: Any] {
        guard let device = current().first(where: { $0.id == id }) else { throw ClusterAdoption.error("stale") }
        let offer = device.offer
        var approval = given
        guard approval.code.count == 6 else { throw SettingsManifestError(status: 422, message: "Type the 6-digit code shown on \(offer.name).") }
        guard let address = await address() else { throw Self.noAddress }
        let taken = host.withKernel { $0.device(offer.deviceId).map { $0.state != .removed } ?? false } ?? (offer.deviceId == ClusterHost.deviceID(host.ownName))
        guard !taken else { throw SettingsManifestError(status: 409, message: "Another device here is already called \(offer.name). Rename the new one, then try again.") }
        let key = try host.deviceKey()
        var join = JoinApproval(requestId: id, publicKey: offer.publicKey, tailnetNode: "", tier: .member,
                                roles: offer.roles.compactMap(ClusterRole.init(rawValue:)).sorted(), nonce: offer.nonce,
                                expiresAt: offer.expiresAt, code: approval.code, signerId: "")
        var items = host.hasCluster ? ClusterSettings.share() : []
        let founding = !host.hasCluster
        if founding {
            // No cluster yet: this Mac will be its first owner, so only its own owner can approve here.
            guard local else { throw SettingsManifestError(status: 403, message: ClusterDevicesPage.signedReason) }
            guard await ClusterSettings.confirmOwner("adopt \(offer.name) into your cluster") else {
                throw SettingsManifestError(status: 403, message: "Not confirmed, so nothing changed.")
            }
        } else {
            try await ClusterSettings.signatures(&approval, local: local, reason: "adopt \(offer.name) into your cluster", { me in
                join.signerId = me
                return try ClusterText.approval(join)
            }, also: items)
            join.signerId = approval.signerId
            join.signature = approval.signature
            // Before the new device hears anything: without an owner's signature nobody can use up a guess.
            try ClusterSettings.kernel { try $0.checkSigned(join) }
        }

        let link = AdoptionLink(NWConnection(to: device.endpoint, using: LocalNetwork.parameters()))
        defer { link.close() }
        try await link.open()
        let main = try AdoptionByMain(offer: offer, code: approval.code, mainKey: key.publicKey)
        let invite = try main.invite(await link.ask(main.start()), address: address, requestId: id)
        try main.accepted(await link.ask(invite))

        // Both sides proved the code. From here it's an ordinary join with an ordinary approval.
        let kernel = try host.foundIfNeeded(now: ClusterSettings.now())
        if founding {
            guard let me = kernel.coordinatorId else { throw ClusterAdoption.error("") }
            items = ClusterSettings.share()
            join.signerId = me
            join.signature = try host.sign(try ClusterText.approval(join))
            approval.signerId = me
            for item in items { approval.also[item.key] = try host.sign(try ClusterText.setting(key: item.key, value: item.value, revision: item.revision, signerId: me)) }
        }
        try ClusterSettings.kernel {
            _ = try $0.requestJoin(deviceId: offer.deviceId, name: offer.name, publicKey: offer.publicKey, tier: .member, requestedRoles: join.roles,
                                   nonce: offer.nonce, tailnetNode: nil, proto: offer.protocol, now: ClusterSettings.now(),
                                   adopted: (id, join.code, offer.expiresAt))
        }
        let result = try ClusterSettings.admit(join, items, approval, s)
        found.removeAll { $0.id == id }
        // The device also asks by itself when this last message gets lost.
        try? await link.send(main.done())
        link.finish()
        ClusterSettings.refresh(s)
        return result
    }
}
#endif
