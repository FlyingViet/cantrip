import AppKit
import Combine
import Foundation
import LocalAuthentication
#if canImport(CantripCluster)
import CantripCluster

/// Settings once there is more than one device (design section 19): scopes on every field, the
/// Devices page, `?device=`, signed changes and the coordinator's sync into the kernel. On a
/// single device every entry point returns before touching anything, so the manifest, its
/// revision and what Cantrip runs are what they were.
@MainActor
enum ClusterSettings {
    nonisolated static let seedPrefix = "seed."
    /// Cluster values that have their own screens and so aren't manifest fields.
    static let unlisted = ["modelTiers", "limitFallbackEntries", "councilMembers", "councilScope", "tabSections"]

    static var host = ClusterHost.shared
    static var member = ClusterMember.shared
    static var bundles = ClusterBundles()
    /// Touch ID or the Mac's password, before this Mac's key signs anything.
    static var confirmOwner: (String) async -> Bool = { reason in
        let context = LAContext()
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: nil) else { return false }
        return (try? await context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason)) ?? false
    }
    /// The AI backends this Mac is signed in to. The full probe and every later change of a backend's
    /// status record the same ones; tests replace it.
    static var signins: () -> [String: SigninState] = { ClusterProbe.signins(BackendStatusMonitor.shared.statuses) }
    /// What this Mac can do; tests replace it.
    static var probe: () async -> ClusterProbe = {
        let signins = Self.signins()
        let serves = RemoteControlServer.activeServer?.activePort != nil
        let lanPort = AppSettings.shared.remoteLANStatus?.port
        return await Task.detached(priority: .utility) {
            var probe = ClusterProbe.run(signins: signins)
            // Clients reach a tab here through this device's own server.
            if serves { probe.capabilities.append(TabMoves.capability) }
            probe.capabilities += ServiceRunner.shared.capabilities() + [StandbyFeed.capability] + (VoterStore.binary == nil ? [] : ["voter"])
            // Where the other devices find this one, should it coordinate one day.
            if serves, let address = await ownAddress() { probe.details["address"] = address }
            // And paired clients its encrypted LAN port.
            if let lanPort { probe.details["direct"] = RemoteLANAddresses.ipv4().map { "\($0):\(lanPort)" } }
            return probe
        }.value
    }
    static var ownAddress: @Sendable () async -> String? = { await ClusterAdoptionHost.shared.address() }
    static var checkBackend: (String) -> Void = { id in MonitoredBackend(rawValue: id).map { BackendStatusMonitor.shared.check([$0]) } }
    static var workersFile = FleetConfigFile.defaultURL
    static var commandSeconds = 10.0

    private static var watch: AnyCancellable?
    private static var statusWatch: AnyCancellable?
    private static var observer: NSObjectProtocol?
    private static var selfProbedAt: Date?
    private static var probing = false
    private static var bodies: (at: Date, all: [String: String])?
    private static var applying = false
    private static var settledCoordinatorEpoch: Int?
    private static var wasMember = false

    /// Reads the bundles again on the next request (a change shows within 20 seconds anyway).
    static func forgetBundles() { bodies = nil }

    static func now() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    // MARK: Which kind of device this is

    static var membership: ClusterMember.Membership? { member.membership }

    /// Another device is in the cluster, or something is waiting for the owner.
    static var coordinates: Bool {
        guard host.hasCluster else { return false }
        return host.withKernel { k in
            k.devices().count > 1 || !k.pendingRequests(now: now()).isEmpty || !k.approverRequests(now: now()).isEmpty || !k.approvers().isEmpty
        } ?? false
    }

    static var isClustered: Bool { membership != nil || coordinates }

    /// Whether settings are shared with another full member (a Linux member takes none).
    static func shares(_ k: ClusterKernel) -> Bool { k.devices().contains { $0.tier == .member && $0.id != k.coordinatorId } }

    static func isCoordinatorSharing() -> Bool { host.hasCluster && host.withKernel(shares) == true }

    // MARK: Start

    static func start(_ s: AppSettings = .shared) {
        member.local = .init(
            apply: { key, value in applyValue(key, value, s) },
            settings: { ownSettings(s) },
            run: { command in await runCommand(command, s) },
            probe: { await probe() },
            bundles: bundles,
            services: .shared,
            upgrades: .shared)
        member.onHomeCopy = { on in HomeCopyControl.receiver.set(on) }
        host.onServices = { device, said, k in ServiceKeeper.shared.heard(device, said, k) }
        host.onUpgrade = { device, said, k in UpgradeKeeper.shared.heard(device, said, k) }
        GracefulRestartCoordinator.shared.onRestart = { UpgradeAgent.shared.willRestart() }
        RemoteMaintenance.willRelaunch = { MainActor.assumeIsolated { leavesNow() } }
        NSWorkspace.shared.notificationCenter.addObserver(forName: NSWorkspace.willPowerOffNotification, object: nil, queue: .main) { _ in
            MainActor.assumeIsolated { leavesNow() } // The Mac restarts or shuts down because someone, or an update, asked for it.
        }
        host.settleFiles()
        let changed: @Sendable () -> Void = { DispatchQueue.main.async { MainActor.assumeIsolated { refresh(s) } } }
        member.onFollow = {
            HomeCopyControl.receiver.stop() // It may wait at a device that is gone.
            changed()
            ClusterLink.shared.stop() // What it still waits for was the last coordinator's.
            ClusterLink.shared.start()
            TabShipper.shared.again()
        }
        host.clients.gone = { id in RemoteControlServer.activeServer?.forget(client: id) }
        host.clients.tokens = { SettingsManifest.pairingTokens(s) }
        host.clients.replaceToken = { SettingsManifest.replacePairingToken(s) }
        host.clients.onChange = {
            DispatchQueue.main.async { MainActor.assumeIsolated { RemoteControlServer.activeServer?.refreshClientLANKeys(); refresh(s) } }
        }
        host.onChange = changed
        host.clients.takeover.onPromoted = {
            DispatchQueue.main.async { MainActor.assumeIsolated {
                CantripHomeDelegations.shared.noteCoordinatorTakeover()
                ClusterRunner.shared.reloadSaved()
                member.reload()
                hydrateTabSectionsFromKernel(s)
                refresh(s)
            } }
        }
        member.onChange = changed
        // `cantrip cluster` works on the files from its own process; this is how it tells the app.
        observer = DistributedNotificationCenter.default().addObserver(forName: Notification.Name(notice), object: nil, queue: .main) { _ in
            MainActor.assumeIsolated {
                host.settleFiles()
                member.reload()
                forgetBundles() // `cantrip cluster service` may have changed the draft.
                refresh(s)
            }
        }
        refresh(s)
    }

    nonisolated static let notice = "com.cantrip.cluster.changed"
    nonisolated static func announce() { DistributedNotificationCenter.default().postNotificationName(Notification.Name(notice), object: nil, userInfo: nil, deliverImmediately: true) }

    /// Starts or stops what only a cluster needs, then syncs.
    static func refresh(_ s: AppSettings = .shared) {
        if membership != nil { member.start() } else { member.stop() }
        host.voting.refresh(member) {
            DispatchQueue.main.async { MainActor.assumeIsolated {
                CantripHomeDelegations.shared.noteCoordinatorTakeover()
                ClusterRunner.shared.reloadSaved()
                member.reload()
                hydrateTabSectionsFromKernel(s)
                refresh(s)
            } }
        }
        watchSuccession(s)
        HomeCopyControl.refresh(s)
        let needed = membership != nil || isCoordinatorSharing()
        if needed, watch == nil {
            watch = s.objectWillChange.debounce(for: .milliseconds(300), scheduler: DispatchQueue.main).sink { _ in
                MainActor.assumeIsolated { settle(s) }
            }
        } else if !needed {
            watch = nil
        }
        if isClustered, statusWatch == nil {
            statusWatch = BackendStatusMonitor.shared.$statuses.dropFirst().debounce(for: .seconds(1), scheduler: DispatchQueue.main).sink { _ in
                MainActor.assumeIsolated { membership != nil ? member.probeSoon() : recordOwnSignins() }
            }
        } else if !isClustered {
            statusWatch = nil
        }
        // Each backend's config says whether its sessions share the local tool servers.
        if MCPShared.setClustered(isClustered), let snapshot = MCPRegistry.load() {
            do { _ = try MCPMigration.syncIfStale(snapshot) } catch { Log.write("mcp: couldn't update backend configs: \(error.localizedDescription)") }
        }
        settle(s)
        AgentMemory.run(isCoordinatorSharing())
        TabMoves.shared.refresh()
        OutageWatch.shared.refresh(host, coordinates: membership == nil && host.withKernel { $0.devices().count > 1 } == true)
        WatchInternetRoute.shared.clusterChanged()
        ClusterShareApprovalCards.shared.sync()
        RemoteControlServer.activeServer?.syncClusterPush()
        RemoteControlServer.activeServer?.publishMVCCSnapshot()
    }

    /// Whoever would miss this device hears that it restarts: its coordinator, or the member that watches it.
    static func leavesNow() { membership != nil ? member.leavesNow(.restart) : host.headWatch.leaves(.restart) }

    private static func watchSuccession(_ s: AppSettings) {
        guard membership == nil, host.withKernel({ $0.standbyId != nil || $0.isReplicated }) == true else {
            SuccessionWatch.shared.stop()
            TabShipper.copyOwn(false)
            HomeCopyControl.isSure = true // Nobody else could have taken over.
            return ClusterRunner.shared.confirmOwn()
        }
        let ready: @Sendable () -> Void = {
            ClusterRunner.shared.confirmOwn()
            DispatchQueue.main.async { MainActor.assumeIsolated { HomeCopyControl.sure(s) } }
        }
        SuccessionWatch.shared.start(host, member, ready: ready, stepped: {
            DispatchQueue.main.async { MainActor.assumeIsolated { ClusterRunner.shared.reloadSaved(); refresh(s) } }
        })
    }

    // MARK: Values

    /// The value text a signature covers and a member applies.
    static func text(_ value: SettingValue) -> String { value.fingerprint }

    static func value(_ text: String) -> SettingValue? {
        guard text.count >= 2, text.dropFirst().first == ":" else { return nil }
        let rest = String(text.dropFirst(2))
        switch text.first {
        case "b": return rest == "true" ? .bool(true) : rest == "false" ? .bool(false) : nil
        case "i": return Int(rest).map { .int($0) }
        case "d": return Double(rest).map { .double($0) }
        case "s": return .string(rest)
        default: return nil
        }
    }

    static func current(_ key: String, _ s: AppSettings) -> String? {
        switch key {
        case "modelTiers":
            return "j:" + ClusterBundles.text(s.modelTiers.overrides.mapValues { $0.mapValues { $0.map { ["model": $0.model, "effort": $0.effort] } } })
        case "limitFallbackEntries":
            return "j:" + ClusterBundles.text(s.limitFallbackEntries.map { ["backend": $0.backend, "model": $0.model, "effort": $0.effort] })
        case "councilMembers": return "j:" + ClusterBundles.text(s.councilMembers.map { ["backend": $0.backend, "model": $0.model] })
        case "councilScope": return "s:" + s.councilScope
        case "tabSections":
            return "j:" + ClusterBundles.text(TabSectionStore.load().map { ["id": $0.id.uuidString, "name": $0.name] })
        default: return SettingsManifest.values(s)[key].map(text)
        }
    }

    /// Sets a verified cluster value the way this Mac's Settings would, without checking its
    /// choices: a model this Mac can't use stays named (placement avoids the Mac instead).
    static func applyValue(_ key: String, _ text: String, _ s: AppSettings) -> String? {
        let scope = ClusterSettingScope.of(key)
        guard unlisted.contains(key) || scope?.isCluster == true || scope == .deviceSeeded else { return nil }
        if key == "tabSections" {
            guard text.hasPrefix("j:"),
                  let decoded = try? JSONDecoder().decode([TabSection].self, from: Data(text.dropFirst(2).utf8)) else { return nil }
            var seen: Set<UUID> = []
            let sections = decoded.filter { seen.insert($0.id).inserted }
            applying = true
            defer { applying = false }
            if TabSectionStore.load() != sections { TabSectionStore.save(sections) }
            if let manager = RemoteControlServer.activeServer?.manager, manager.tabSections != sections {
                manager.tabSections = sections
                RemoteControlServer.activeServer?.publishMVCCSnapshot()
            }
            return current(key, s)
        }
        if current(key, s) != text {
            applying = true
            defer { applying = false }
            if text.hasPrefix("j:") {
                guard let object = try? JSONSerialization.jsonObject(with: Data(text.dropFirst(2).utf8)) else { return nil }
                if key == "councilMembers" {
                    guard let members = try? JSONDecoder().decode([CouncilMember].self, from: Data(text.dropFirst(2).utf8)) else { return nil }
                    s.councilMembers = members
                } else {
                    guard !s.applySettings([key: object]).isEmpty else { return nil }
                }
            } else {
                guard let value = value(text) else { return nil }
                SettingsManifest.saveTrusted(key, value, settings: s)
            }
        }
        return current(key, s)
    }

    /// Restores replicated `tabSections` from the kernel into local defaults and the active
    /// `SessionManager` so a newly promoted coordinator displays the cluster's folders without
    /// clobbering them with an empty or stale local list.
    static func hydrateTabSectionsFromKernel(_ s: AppSettings = .shared) {
        guard membership == nil, host.hasCluster,
              let text = host.withKernel({ $0.clusterSettings()["tabSections"] }) ?? nil else { return }
        _ = applyValue("tabSections", text, s)
    }

    /// Runs a moment after settings change in a cluster: the coordinator copies unsigned cluster
    /// values into the kernel; values changed around Settings go back to the approved ones.
    static func settle(_ s: AppSettings = .shared) {
        guard !applying else { return }
        defer { ServiceKeeper.shared.refresh(); UpgradeKeeper.shared.refresh() }
        if let m = membership {
            wasMember = true
            settledCoordinatorEpoch = nil
            for (key, text) in m.values where current(key, s) != text {
                Log.write("cluster: \(key) comes from \(m.coordinatorName); put it back")
                _ = applyValue(key, text, s)
            }
            return
        }
        guard host.hasCluster else {
            settledCoordinatorEpoch = nil
            wasMember = false
            return
        }
        if let (epoch, kernelSections) = host.withKernel({ k -> (Int, String?) in
            (k.coordinatorEpoch, shares(k) ? k.clusterSettings()["tabSections"] : nil)
        }), settledCoordinatorEpoch != epoch {
            if wasMember { CantripHomeDelegations.shared.noteCoordinatorTakeover() }
            if let kernelSections,
               wasMember || settledCoordinatorEpoch != nil || (TabSectionStore.load().isEmpty && kernelSections != "j:[]") {
                _ = applyValue("tabSections", kernelSections, s)
            }
            settledCoordinatorEpoch = epoch
            wasMember = false
        }
        let restore = host.withKernel { k -> [(String, String)] in
            guard shares(k) else { return [] }
            let rows = k.clusterSettings()
            for key in (ClusterSettingScope.keys(.cluster) + unlisted) {
                guard let text = current(key, s), rows[key] != text else { continue }
                _ = try? k.setClusterSetting(key, value: text, baseRevision: k.settingsRevision)
            }
            for key in ClusterSettingScope.keys(.deviceSeeded) {
                guard let text = current(key, s), rows[seedPrefix + key] != text else { continue }
                _ = try? k.setClusterSetting(seedPrefix + key, value: text, baseRevision: k.settingsRevision)
            }
            return ClusterSettingScope.keys(.clusterSigned).compactMap { key in rows[key].flatMap { $0 == current(key, s) ? nil : (key, $0) } }
        } ?? []
        for (key, text) in restore {
            Log.write("cluster: \(key) needs an approval to change; put it back")
            _ = applyValue(key, text, s)
        }
        ClusterShareApprovalCards.shared.sync()
    }

    // MARK: Manifest

    /// Added to the revision only in a cluster, so a single device's hash stays the same.
    static func stamp() -> String? {
        if let m = membership {
            return ClusterBundles.text(["m": m.clusterId, "s": m.state, "r": m.settingsRevision, "o": member.online, "n": m.coordinatorName, "p": m.steps, "l": m.roles,
                                       "t": host.clients.takeover.offer() != nil])
        }
        let found = ClusterAdoptionHost.shared.stamp()
        guard coordinates else { return found }
        let at = now()
        let shared = share(), next = UpgradeKeeper.shared.item() == nil ? nil : UpgradeKeeper.shared.available()
        let votes = voters.map { "\($0.ready)/\($0.total)/\($0.leads)" } ?? ""
        return host.withKernel { k in
            var lines = [votes, "\(k.standbyId ?? "")/\(k.standbyHeard != nil)", "\(k.epoch)/\(k.settingsRevision)/\(k.hasRecoveryKey)", found ?? ""]
            for d in k.devices() {
                lines.append("\(d.id)|\(d.state.rawValue)|\(d.roles.map(\.rawValue))|\(ClusterCrypto.hashHex(d.probeJSON))|\(d.signins.map { "\($0.key)=\($0.value.rawValue)" }.sorted())|\(ClusterReporting.reports(d, coordinator: k.coordinatorId, now: at))")
            }
            lines += k.pendingRequests(now: at).map(\.id) + k.approvers().map(\.id) + k.approverRequests(now: at).map(\.id)
            lines += k.clients().map { "\($0.id)|\($0.name)|\($0.revokedAt ?? 0)" }
            lines += k.secretList().map { "\($0.name)|\($0.version)|\($0.pending)" } + ["\(k.auditEntries().count)"]
            lines += k.leases(now: at).map { "\($0.resource)|\($0.generation)" } + k.holds(now: at).map(\.id)
            lines += shared.map { "\($0.key)|\($0.value)" }
            if let u = k.upgrade() { lines.append("\(u.id)|\(u.state.rawValue)|\(u.reason)|\(u.devices.map { "\($0.key)=\($0.value.step.rawValue):\($0.value.detail)" }.sorted())") }
            if let next { lines.append(next.id) }
            lines += k.services().map { "\($0.name)|\($0.deviceId)|\($0.epoch)|\($0.state.rawValue)|\($0.detail)|\($0.copiedAt / 60_000)" } + ServiceKeeper.shared.portProblems.map { "\($0.key)|\($0.value)" }.sorted()
            return ClusterCrypto.hashHex(lines.joined(separator: "\n"))
        }
    }

    static func scopeLabel(_ scope: ClusterSettingScope, device: String) -> String { scope.isCluster ? "All devices" : device }

    /// Adds scopes to every field and turns the Macs page into Devices. Unchanged on one device.
    static func decorate(_ object: [String: Any], _ s: AppSettings, local: Bool) -> [String: Any] {
        let own = membership
        guard own != nil || coordinates else { return ClusterAdoptionHost.shared.addSection(object, local: local) }
        guard var pages = object["pages"] as? [[String: Any]] else { return object }
        var object = object
        let device = object["mac"] as? String ?? ""
        let revision = host.withKernel { shares($0) ? $0.settingsRevision : nil } ?? nil
        for p in pages.indices {
            var sections = pages[p]["sections"] as? [[String: Any]] ?? []
            for i in sections.indices {
                var fields = sections[i]["fields"] as? [[String: Any]] ?? []
                var labels: [String] = []
                for f in fields.indices {
                    guard let key = fields[f]["key"] as? String, let scope = ClusterSettingScope.of(key) else { continue }
                    fields[f]["scope"] = scope.rawValue
                    labels.append(scopeLabel(scope, device: device))
                    fields[f]["scopeLabel"] = labels.last!
                    guard scope.isCluster else { continue }
                    if let own {
                        fields[f]["readOnly"] = true
                        fields[f]["readOnlyReason"] = member.online ? "Change this on \(own.coordinatorName). It applies to all devices."
                            : "Can't reach \(own.coordinatorName). This is the last value it sent."
                    } else if scope == .clusterSigned, let revision {
                        var signed: [String: Any] = ["kind": "setting", "key": key, "revision": revision + 1]
                        if local {
                            signed["byHost"] = true
                        } else {
                            fields[f]["readOnly"] = true
                            fields[f]["readOnlyReason"] = ClusterDevicesPage.signedReason
                        }
                        fields[f]["signed"] = signed
                    }
                }
                // One label for the section when its fields agree; otherwise one per field.
                if Set(labels).count == 1, labels.count == fields.count {
                    sections[i]["scopeLabel"] = labels[0]
                    for f in fields.indices { fields[f]["scopeLabel"] = nil }
                }
                sections[i]["fields"] = fields
            }
            if pages[p]["id"] as? String == "macs" {
                pages[p]["title"] = "Devices"
                sections = (own.map { memberSections($0, local: local) } ?? coordinatorSections(local: local)) + sections
            }
            pages[p]["sections"] = sections
        }
        object["pages"] = withServices(pages, membership: own, device: device)
        object["cluster"] = own.map { ["name": $0.clusterName, "device": $0.deviceId, "coordinator": $0.coordinatorId, "coordinatorName": $0.coordinatorName] }
            ?? host.withKernel { ["name": $0.clusterName, "device": $0.coordinatorId ?? "", "coordinator": $0.coordinatorId ?? "", "coordinatorName": device] } ?? [:]
        return object
    }

    private static func coordinatorSections(local: Bool) -> [[String: Any]] {
        probeSelfIfStale()
        let shared = share(), services = ServiceKeeper.shared.view(), upgrade = UpgradeKeeper.shared.view(), votes = voters
        let sections = host.withKernel { ClusterDevicesPage.sections(DevicesView($0, local: local, now: now(), share: shared, services: services, upgrade: upgrade, voters: votes)) } ?? []
        // With the requests, above the members: it's what someone adding a device came for.
        let at = (sections.lastIndex { ["cluster", "joinRequests"].contains($0["id"] as? String) } ?? -1) + 1
        let adoption = ClusterAdoptionHost.shared.section(local: local).merging(["scopeLabel": "All devices"]) { $1 }
        return sections[..<at] + [adoption] + sections[at...]
    }

    /// How the voters are, on their coordinator.
    private static var voters: DevicesView.Succession.Voters? {
        host.voting.status.flatMap { $0.voters.count > 1 ? .init(ready: $0.ready.count, total: $0.voters.count, leads: $0.leads) : nil }
    }

    private static func memberSections(_ m: ClusterMember.Membership, local: Bool) -> [[String: Any]] {
        func info(_ key: String, _ label: String, _ value: String, _ tone: String? = nil) -> [String: Any] {
            var f: [String: Any] = ["key": key, "type": "info", "label": label, "value": value]
            if let tone { f["tone"] = tone }
            return f
        }
        var fields = [info("cluster.coordinator", "Coordinated by", m.coordinatorName)]
        if member.online {
            fields.append(info("cluster.link", "Connection", "Connected"))
        } else {
            let when = m.lastHeartbeat == 0 ? "Not connected yet" : "Settings from \(Date(timeIntervalSince1970: Double(m.lastHeartbeat) / 1000).formatted(date: .abbreviated, time: .shortened)) · can't reach \(m.coordinatorName)"
            fields.append(info("cluster.link", "Connection", when, "warning"))
        }
        if host.clients.takeover.offer() != nil {
            let here = SettingsManifest.displayName
            fields.append(local ? ["key": "cluster.takeOver", "type": "action", "label": "Take Over From \(m.coordinatorName)…",
                                   "signed": ["kind": "takeOver", "name": m.coordinatorName, "host": here, "byHost": true] as [String: Any]]
                : info("cluster.takeOver", "Taking over", "\(here) can. Let it in Cantrip on your phone, or on \(here)"))
        }
        for (i, step) in m.steps.sorted(by: { $0.key < $1.key }).flatMap(\.value).enumerated() { fields.append(info("cluster.step.\(i)", "Needs you", step, "warning")) }
        return [["id": "cluster", "title": m.clusterName, "fields": fields, "scopeLabel": "All devices",
                 "footer": "See every device, approve joins and change shared settings on \(m.coordinatorName)."]]
    }

    // MARK: What an approval also signs

    /// Policy, tool servers, skills and permission settings that differ from the last approved version.
    static func share() -> [ClusterShareItem] {
        guard host.hasCluster else { return [] }
        if bodies == nil || Date().timeIntervalSince(bodies!.at) > 20 { bodies = (Date(), bundles.bodies()) }
        let all = bodies?.all ?? [:]
        let settings = SettingsManifest.values(.shared)
        return host.withKernel { k in
            let rows = Dictionary(k.settingRows().map { ($0.key, $0) }, uniquingKeysWith: { $1 })
            var items: [ClusterShareItem] = []
            func offer(_ key: String, _ label: String, _ value: String) {
                if let row = rows[key], row.value == value,
                   k.refusedSignedSettings([(row.key, row.value, row.revision, row.signerId, row.signature)]).isEmpty { return }
                items.append(ClusterShareItem(key: key, label: label, value: value, revision: k.settingsRevision + 1 + items.count))
            }
            for key in [ClusterBundles.policyKey, ClusterBundles.mcpKey, ClusterBundles.skillsKey, ClusterBundles.servicesKey] {
                guard let body = all[key] ?? (rows[key] == nil ? nil : "{}"), let hash = try? k.putBlob(body) else { continue }
                offer(key, ClusterBundles.labels[key]!, hash)
            }
            for key in ClusterSettingScope.keys(.clusterSigned) {
                // Afterwards a different value here is put back, not offered (`settle`).
                guard let value = rows[key]?.value ?? settings[key].map(text) else { continue }
                offer(key, signedLabels[key] ?? key, value)
            }
            return items
        } ?? []
    }

    static let signedLabels = ["allowActions": "Act on my behalf", "claudePermissionMode": "Claude Code permissions", "copilotAllowTools": "Copilot tools",
                               "codexPermissionMode": "Codex permissions", "agyPermissionMode": "Antigravity permissions"]

    /// Writes what the approval signed, in order. Anything that changed meanwhile stays offered.
    static func applyShare(_ items: [ClusterShareItem], signer: String, signatures: [String: String]) {
        _ = host.withKernel { k in
            for item in items {
                guard let signature = signatures[item.key],
                      (try? k.setClusterSetting(item.key, value: item.value, baseRevision: k.settingsRevision, signerId: signer, signature: signature)) != nil else { break }
            }
            try? k.pruneBlobs(keep: items.map(\.value))
        }
    }

    // MARK: This Mac's own probe

    private static func probeSelfIfStale(force: Bool = false) {
        guard !probing, force || selfProbedAt.map({ Date().timeIntervalSince($0) > 300 }) ?? true else { return }
        probing = true
        Task { @MainActor in
            await probeSelf()
            probing = false
        }
    }

    static func probeSelf() async {
        let report = await probe()
        selfProbedAt = Date()
        guard let details = try? JSONSerialization.data(withJSONObject: report.details, options: [.sortedKeys]) else { return }
        _ = host.withKernel { k in
            guard let id = k.coordinatorId else { return }
            _ = try? k.recordProbe(id, capabilities: report.capabilities, signins: report.signins, detailsJSON: String(decoding: details, as: UTF8.self), proto: ClusterProtocol.version, now: now())
        }
    }

    static func recordOwnSignins() {
        let signins = Self.signins()
        _ = host.withKernel { k in
            guard let id = k.coordinatorId, let d = k.device(id), d.signins != signins else { return }
            let caps = d.capabilities.filter { !$0.hasPrefix("backend:") } + signins.filter { $0.value == .verified }.map { "backend:\($0.key)" }
            _ = try? k.recordProbe(id, capabilities: caps, signins: signins, detailsJSON: d.probeJSON, proto: d.proto, now: now())
        }
    }

    // MARK: Requests

    static func failure(_ error: Error) -> SettingsManifestError {
        if let e = error as? ClusterError { return SettingsManifestError(status: e.status, message: e.message) }
        return error as? SettingsManifestError ?? SettingsManifestError(status: 500, message: error.localizedDescription)
    }

    struct Approval {
        var signerId = ""
        var code = ""
        var signature = ""
        var also: [String: String] = [:]
        init(_ json: Any?) {
            guard let json = json as? [String: Any] else { return }
            signerId = json["signerId"] as? String ?? ""
            code = (json["code"] as? String ?? "").filter(\.isNumber)
            signature = json["signature"] as? String ?? ""
            also = json["also"] as? [String: String] ?? [:]
        }
    }

    /// Signs `texts` as this Mac after Touch ID, or takes the paired client's signatures.
    static func signatures(_ approval: inout Approval, local: Bool, reason: String, _ main: (String) throws -> String, also: [ClusterShareItem]) async throws {
        guard local else {
            guard !approval.signerId.isEmpty, !approval.signature.isEmpty else { throw SettingsManifestError(status: 403, message: ClusterDevicesPage.signedReason) }
            return
        }
        guard await confirmOwner(reason) else { throw SettingsManifestError(status: 403, message: "Not confirmed, so nothing changed.") }
        guard let me = host.withKernel({ $0.coordinatorId }) ?? nil else { throw SettingsManifestError(status: 404, message: "This Mac has no cluster.") }
        approval.signerId = me
        approval.signature = try host.sign(try main(me))
        for item in also { approval.also[item.key] = try host.sign(try ClusterText.setting(key: item.key, value: item.value, revision: item.revision, signerId: me)) }
    }

    static func kernel<T>(_ body: (ClusterKernel) throws -> T) throws -> T {
        do {
            guard let value = try host.withKernel(body) else { throw SettingsManifestError(status: 404, message: "This Mac doesn't coordinate a cluster.") }
            return value
        } catch { throw failure(error) }
    }

    /// `{"action": "cluster.…"}`. Nil when it isn't one of ours.
    static func perform(_ json: [String: Any], _ s: AppSettings, local: Bool) async throws -> [String: Any]? {
        guard let action = json["action"] as? String, action.hasPrefix("cluster.") else { return nil }
        if let adoption = try await ClusterAdoptionHost.shared.perform(action, json, s, local: local) { return adoption }
        if action == "cluster.takeOver" {
            guard local else { throw SettingsManifestError(status: 403, message: "Do this on \(SettingsManifest.displayName), or in Cantrip on your phone.") }
            do {
                return try await host.clients.takeover.atConsole { from in
                    guard await confirmOwner("take over from \(from)") else { throw SettingsManifestError(status: 403, message: "Not confirmed, so nothing changed.") }
                }
            } catch { throw failure(error) }
        }
        // The first approver asks while this Mac is still alone in its cluster.
        guard coordinates || (action == "cluster.enroll" && host.hasCluster) else { throw SettingsManifestError(status: 422, message: "There's no action \(action).") }
        defer { refresh(s) }
        let parts = action.split(separator: ".", maxSplits: 2).map(String.init)
        let verb = parts.count > 1 ? parts[1] : "", target = parts.count > 2 ? parts[2] : ""
        var approval = Approval(json["approval"])
        let at = now()
        do {
            switch verb {
            case "approve":
                let request = try kernel { k -> JoinRequest in
                    guard let r = k.pendingRequests(now: at).first(where: { $0.id == target }) else { throw ClusterError(code: "no-request", message: "That join request expired. Start the join again on the device.", status: 410) }
                    return r
                }
                var join = JoinApproval(requestId: request.id, publicKey: request.publicKey, tailnetNode: request.tailnetNode, tier: request.tier,
                                        roles: request.requestedRoles.sorted(), nonce: request.nonce, expiresAt: request.expiresAt, code: approval.code, signerId: "")
                let items = request.tier == .member ? share() : []
                try await signatures(&approval, local: local, reason: "let \(request.name) join your cluster", { me in
                    join.signerId = me
                    return try ClusterText.approval(join)
                }, also: items)
                join.signerId = approval.signerId
                join.signature = approval.signature
                return try admit(join, items, approval, s)
            case "share":
                let items = share()
                guard let first = items.first else { return ["message": "Every device already has the latest version."] }
                // The approval's own signature is the first item's; the rest ride along.
                try await signatures(&approval, local: local, reason: "share changed settings with all your devices", { me in
                    try ClusterText.setting(key: first.key, value: first.value, revision: first.revision, signerId: me)
                }, also: items)
                guard approval.also[first.key] != nil else { throw SettingsManifestError(status: 403, message: ClusterDevicesPage.signedReason) }
                let before = try kernel { $0.settingsRevision }
                applyShare(items, signer: approval.signerId, signatures: approval.also)
                sealCredentials()
                let after = try kernel { $0.settingsRevision }
                guard after > before else { throw SettingsManifestError(status: 409, message: "These changed since the page loaded, or this device may not approve. Reload and try again.") }
                return ["message": "Shared with all devices."]
            case "upgrade":
                guard let item = UpgradeKeeper.shared.item() else { return ["message": "Every device already has this build."] }
                try await signatures(&approval, local: local, reason: "\(item.label.prefix(1).lowercased())\(item.label.dropFirst()) on all your devices", { me in
                    try ClusterText.setting(key: item.key, value: item.value, revision: item.revision, signerId: me)
                }, also: [item])
                guard let signature = approval.also[item.key] else { throw SettingsManifestError(status: 403, message: ClusterDevicesPage.signedReason) }
                try kernel { _ = try UpgradeKeeper.start($0, item, signer: approval.signerId, signature: signature, now: at) }
                return ["message": "Started. One device at a time, this one last."]
            case "upgradePause", "upgradeResume", "upgradeAbort":
                // No message: the page's own status says it, and a note under Pause would outlive Resume.
                _ = try kernel { try UpgradeKeeper.change($0, String(verb.dropFirst("upgrade".count)).lowercased(), now: at) }
                return [:]
            case "remove", "removeLost":
                let lost = verb == "removeLost"
                let (device, epoch) = try kernel { k -> (DeviceRecord, Int) in
                    guard let d = k.device(target), d.state != .removed else { throw ClusterError(code: "unknown-device", message: "That device is no longer in the cluster.", status: 404) }
                    return (d, k.epoch)
                }
                try await signatures(&approval, local: local, reason: "remove \(device.name) from your cluster", { me in
                    try ClusterText.removal(deviceId: device.id, publicKey: device.publicKey, epoch: epoch, signerId: me, lost: lost)
                }, also: [])
                let result = try kernel { try $0.remove(device.id, signerId: approval.signerId, signature: approval.signature, lost: lost, now: at) }
                Log.write("cluster: \(approval.signerId) removed \(device.id)")
                return ["message": "Removed \(device.name). Its key no longer works.\(result.rotate.isEmpty ? "" : " Change these where they were issued: \(result.rotate.map(ClusterClientKeys.secretLabel).joined(separator: ", ")).")"]
            case "revoke":
                let (client, epoch) = try kernel { k -> (ClusterApprover, Int) in
                    guard let a = k.approver(target) else { throw ClusterError(code: "no-approver", message: "That device can no longer approve.", status: 404) }
                    return (a, k.epoch)
                }
                try await signatures(&approval, local: local, reason: "stop \(client.name) from approving", { me in
                    try ClusterText.approverRevoke(id: client.id, publicKey: client.publicKey, epoch: epoch, signerId: me)
                }, also: [])
                try kernel { try $0.revokeApprover(client.id, signerId: approval.signerId, signature: approval.signature, now: at) }
                Log.write("cluster: \(approval.signerId) revoked approver \(client.id)")
                return ["message": "\(client.name) can no longer approve."]
            case "unpair":
                let (client, epoch) = try kernel { k -> (ClusterClient, Int) in
                    guard let c = k.clients().first(where: { $0.id == target && $0.revokedAt == nil }) else { throw ClusterError(code: "no-client", message: "That device is no longer paired.", status: 404) }
                    return (c, k.epoch)
                }
                try await signatures(&approval, local: local, reason: "remove \(client.name) from your paired devices", { me in
                    try ClusterText.approverRevoke(id: client.id, publicKey: client.publicKey, epoch: epoch, signerId: me)
                }, also: [])
                let others = try kernel { try $0.revokeClient(client.id, signerId: approval.signerId, signature: approval.signature, now: at) }
                host.clients.changed()
                Log.write("cluster: \(approval.signerId) removed the paired device \(client.id)")
                let also = others.map(\.name).joined(separator: ", ")
                return ["message": "Removed \(client.name). It can't connect any more, and the pairing code it used was replaced.\(also.isEmpty ? "" : " These were paired with the same code: \(also). Remove any you don't know.")"]
            case "enroll":
                guard let who = json["approver"] as? [String: Any], let id = who["id"] as? String, let key = who["publicKey"] as? String else {
                    throw SettingsManifestError(status: 422, message: "Update Cantrip on this device to approve with it.")
                }
                let request = try kernel { try $0.requestApprover(id: id, name: who["name"] as? String ?? "", publicKey: key, now: at) }
                return ["message": waiting(request)]
            case "trust":
                guard local else { throw SettingsManifestError(status: 403, message: "Confirm this once on \(SettingsManifest.displayName).") }
                guard let request = try kernel({ $0.approverRequests(now: at).first { $0.id == target } }) else {
                    throw SettingsManifestError(status: 404, message: "That device is no longer waiting. Ask again on it.")
                }
                try await signatures(&approval, local: true, reason: "let \(request.attested ? "" : "the unverified device ")\(request.name) (key \(ClusterCrypto.fingerprint(request.publicKey))) approve for your cluster", { me in
                    try ClusterText.approver(id: request.id, name: request.name, publicKey: request.publicKey, nonce: request.nonce, signerId: me)
                }, also: [])
                try kernel { _ = try $0.addApprover(request.id, signerId: approval.signerId, signature: approval.signature, now: at) }
                Log.write("cluster: \(request.id) may approve")
                return ["message": "\(request.name) can approve now."]
            case "standby", "standbyOff":
                guard local else { throw SettingsManifestError(status: 403, message: "Do this once on \(SettingsManifest.displayName).") }
                let d = verb == "standby" ? try kernel { try $0.liveDevice(target) } : nil
                if let d, !d.capabilities.contains(StandbyFeed.capability) { throw SettingsManifestError(status: 409, message: "Update Cantrip on \(d.name) first: its version can't keep a copy.") }
                guard await confirmOwner(d.map { "let \($0.name) keep a copy of your cluster and take over one day" } ?? "stop keeping a copy of your cluster on another device") else {
                    throw SettingsManifestError(status: 403, message: "Not confirmed, so nothing changed.")
                }
                try kernel { k in
                    if let d { try k.chooseStandby(d.id, me: k.coordinatorId ?? "", sign: host.sign) } else { try k.setStandby(nil) }
                }
                Log.write("cluster-standby: \(d.map { "\($0.id) was chosen" } ?? "switched off")")
                return ["message": d.map { "\($0.name) keeps a copy from now on." } ?? "No device keeps a copy any more."]
            case "refuse":
                try kernel { try $0.refuseRequest(target) }
                return ["message": "Refused."]
            case "autoPlace":
                try kernel { try $0.setAutoPlace(target == "on") }
                Log.write("cluster: automatic placement \(target == "on" ? "on" : "off")")
                return ["message": target == "on" ? "New tabs start on the device with the most room." : "New tabs start on \(SettingsManifest.displayName)."]
            case "cordon":
                let d = try kernel { try $0.cordon(target) }
                return ["message": "\(d.name) takes no new work."]
            case "uncordon":
                let d = try kernel { try $0.uncordon(target) }
                return ["message": "\(d.name) takes new work again."]
            case "drain":
                let d = try kernel { try $0.drain(target, deadline: at + 600_000, now: at) }
                return ["message": d.state == .drained ? "\(d.name) is drained." : "\(d.name) is finishing its work."]
            case "breakLease":
                try kernel { try $0.breakLease(target) }
                return ["message": "The lease is free."]
            case "liftHold":
                try kernel { try $0.liftHold(target) }
                return ["message": "Hold lifted."]
            case "serviceMove":
                // A service's name has no dot; a device's may.
                guard let dot = target.firstIndex(of: ".") else { break }
                return ["message": try ServiceKeeper.shared.perform(verb, String(target[..<dot]), to: String(target[target.index(after: dot)...]))]
            case "serviceRestart", "serviceStop", "serviceStart":
                return ["message": try ServiceKeeper.shared.perform(verb, target)]
            case "check":
                if target == (try kernel { $0.coordinatorId }) {
                    await probeSelf()
                    return ["message": "Checked."]
                }
                try kernel { try $0.requestProbe(target) }
                return ["message": "Asked. The answer shows here in a few seconds."]
            case "verify":
                guard let dot = target.lastIndex(of: "."), let backend = MonitoredBackend(rawValue: String(target[target.index(after: dot)...])) else { break }
                let device = String(target[..<dot])
                if device == (try kernel { $0.coordinatorId }) {
                    checkBackend(backend.rawValue)
                    return ["message": "Checking \(backend.name)."]
                }
                _ = try await command(device, ["verify": backend.rawValue])
                return ["message": "Checking \(backend.name). The answer shows here in a few seconds."]
            case "settings":
                return ["device": target, "message": "Update Cantrip on this device to change another device's settings here."]
            default: break
            }
        } catch { throw failure(error) }
        throw SettingsManifestError(status: 422, message: "There's no action \(action).")
    }

    static func waiting(_ r: ApproverRequest) -> String {
        "Now open Settings › Devices in Cantrip on \(SettingsManifest.displayName) and let \(r.name) approve. Check that both show \(ClusterCrypto.fingerprint(r.publicKey))."
    }

    /// The one way in, for a join and an adoption alike.
    static func admit(_ join: JoinApproval, _ items: [ClusterShareItem], _ approval: Approval, _ s: AppSettings) throws -> [String: Any] {
        let device = try kernel { try $0.admit(join, now: now()) }
        if join.tier == .member { applyShare(items, signer: approval.signerId, signatures: approval.also) }
        Log.write("cluster: \(approval.signerId) approved \(device.id) as \(device.tier.rawValue)")
        admitted(device.id, s)
        probeSelfIfStale(force: true)
        return ["message": "\(device.name) joined."]
    }

    /// After an approval, from the app or from `cantrip cluster approve`: seals the credentials in
    /// scope for the new device, copies the worker list as it is, then the settings.
    static func admitted(_ id: String, _ s: AppSettings = .shared) {
        guard let key = try? host.deviceKey() else { return }
        _ = host.withKernel { k in
            guard let me = k.coordinatorId else { return }
            k.resealFor(id, reader: (me, key))
            if k.attachedWorkers().isEmpty { try? k.saveAttachedWorkers(ClusterCLI.migrationPlan(try? Data(contentsOf: workersFile)), source: "workers.json") }
        }
        sealCredentials()
        settle(s)
    }

    /// Tool-server credentials replaced by references: sealed for this Mac only. The owner widens scopes, never this.
    static func sealCredentials() {
        guard let key = try? host.deviceKey() else { return }
        let credentials = bundles.servers().credentials
        _ = host.withKernel { k in
            guard let me = k.coordinatorId, shares(k) else { return }
            for (name, value) in credentials.sorted(by: { $0.key < $1.key }) {
                if k.envelope(name) != nil, let old = try? k.openSecret(name, reader: (me, key)), old == Array(value.utf8) { continue }
                let scope = k.envelope(name)?.scope ?? SecretScope(devices: [me])
                _ = try? k.putSecret(name, value: Array(value.utf8), scope: scope, writer: (me, key))
            }
        }
    }

    // MARK: Signed settings and members' refusals

    /// For `{"changes"}`: refuses cluster values on a member, and gets the approval a signed one
    /// needs. The returned step writes the signed row; run it after every other check passed and
    /// before saving.
    static func prepare(_ changes: [String: Any], approvals: Any?, _ s: AppSettings, local: Bool) async throws -> (() throws -> Void)? {
        let shared = changes.keys.filter { ClusterSettingScope.of($0)?.isCluster == true }
        guard !shared.isEmpty else { return nil }
        if let m = membership {
            let reason = "Change this on \(m.coordinatorName). It applies to all devices."
            throw SettingsManifestError(status: 422, message: reason, fields: Dictionary(shared.map { ($0, reason) }, uniquingKeysWith: { $1 }))
        }
        guard isCoordinatorSharing() else { return nil }
        let values = SettingsManifest.values(s)
        let signed = shared.filter { ClusterSettingScope.of($0) == .clusterSigned && SettingValue(json: changes[$0]!) != values[$0] }
        guard let key = signed.first, let value = SettingValue(json: changes[key]!) else { return nil }
        guard signed.count == 1 else { throw SettingsManifestError(status: 422, message: "Change one of these at a time: each needs its own approval.") }
        let label = signedLabels[key] ?? key
        var approval = Approval((approvals as? [String: Any])?[key])
        let revision = try kernel { $0.settingsRevision }
        do {
            try await signatures(&approval, local: local, reason: "change “\(label)” on all your devices", { me in
                try ClusterText.setting(key: key, value: text(value), revision: revision + 1, signerId: me)
            }, also: [])
        } catch { throw failure(error) }
        return {
            try kernel { _ = try $0.setClusterSetting(key, value: text(value), baseRevision: revision, signerId: approval.signerId, signature: approval.signature) }
            Log.write("cluster: \(approval.signerId) approved a change to \(key)")
        }
    }

    /// Why `cantrip config set` can't change these in a cluster; nil when it can.
    static func configRefusal(_ keys: [String]) -> String? {
        let shared = keys.filter { ClusterSettingScope.of($0)?.isCluster == true || unlisted.contains($0) || $0.hasPrefix("limitFallback") }
        guard let first = shared.sorted().first else { return nil }
        if let m = membership { return "\(first) comes from \(m.coordinatorName) and applies to all devices. Change it there." }
        guard isCoordinatorSharing(), let signed = shared.sorted().first(where: { ClusterSettingScope.of($0) == .clusterSigned }) else { return nil }
        return "\(signed) applies to all devices and needs your approval. Change it in Cantrip's Settings on this Mac or on a paired device that can approve."
    }

    // MARK: ?device=

    static func isThisDevice(_ id: String) -> Bool {
        if let m = membership { return m.deviceId == id }
        return (host.withKernel { $0.coordinatorId } ?? nil) == id
    }

    /// Another member's Device and Pinned settings, as it last reported them.
    static func manifest(device id: String) throws -> [String: Any] {
        guard coordinates else { throw SettingsManifestError(status: 404, message: "There's no other device here.") }
        return try kernel { k in
            guard let d = k.device(id), d.state != .removed else { throw ClusterError(code: "unknown-device", message: "That device is no longer in the cluster.", status: 404) }
            guard let saved = k.deviceSettings(id), var object = ClusterBundles.object(saved.manifest) else {
                throw ClusterError(code: "no-settings", message: "\(d.name) hasn't sent its settings yet.", status: 404)
            }
            object["device"] = id
            object["mac"] = d.name
            object["local"] = false
            object["revision"] = saved.revision
            return object
        }
    }

    static func handle(device id: String, _ json: [String: Any]) async throws -> [String: Any] {
        let before = try manifest(device: id)
        var body: [String: Any] = [:]
        if let changes = json["changes"] as? [String: Any] {
            guard sameValues(json["revision"], before["revision"] as? String ?? "") else {
                throw SettingsManifestError(status: 409, message: "Settings changed on another device. They've been reloaded; try again.")
            }
            body = ["changes": changes, "revision": json["revision"]!]
        } else if let action = json["action"] as? String {
            body["action"] = action
        } else {
            throw SettingsManifestError(status: 400, message: "Send changes with the revision you loaded, or an action.")
        }
        let reply = try await command(id, body)
        var object = try manifest(device: id)
        if let result = reply["result"] as? [String: Any], !result.isEmpty { object["result"] = result }
        return object
    }

    private static func command(_ device: String, _ body: [String: Any]) async throws -> [String: Any] {
        let (id, name) = try kernel { k in (try k.queueCommand(device, body: ClusterBundles.text(body), now: now()), k.device(device)?.name ?? device) }
        guard let reply = await host.result(of: id, seconds: commandSeconds) else {
            _ = host.withKernel { try? $0.cancelCommand(id) }
            throw SettingsManifestError(status: 504, message: host.wasDelivered(id) ? "\(name) got the change but hasn't confirmed it. Reload to see its settings."
                : "\(name) didn't answer, so nothing changed.")
        }
        if let error = reply["error"] as? String {
            throw SettingsManifestError(status: reply["status"] as? Int ?? 422, message: error, fields: reply["fields"] as? [String: String] ?? [:])
        }
        return reply
    }

    // MARK: On the member

    /// Its Device and Pinned settings for the coordinator. Pinned values are on or off only, and
    /// what could cut the device off, or hand out a credential, is read-only.
    static func ownSettings(_ s: AppSettings) -> (revision: String, manifest: [String: Any]) {
        let elsewhere = "Change this on \(SettingsManifest.displayName)."
        var pages: [[String: Any]] = []
        for page in SettingsManifest.pages(s, local: false) {
            var sections: [[String: Any]] = []
            for section in page.sections {
                var fields: [[String: Any]] = []
                for field in section.fields {
                    guard let scope = ClusterSettingScope.of(field.key), !scope.isCluster, field.access != .macApp, !isServiceField(field.key) else { continue }
                    var f = field.json(local: false)
                    f["scope"] = scope.rawValue
                    if let shown = field.visibleWhen, ClusterSettingScope.of(shown.key)?.isCluster == true { f["visibleWhen"] = nil }
                    if scope == .pinned {
                        let on: Bool
                        switch field.value {
                        case .bool(let b)?: on = b
                        case .string(let t)?: on = !t.isEmpty
                        default: on = field.value != nil
                        }
                        f = ["key": field.key, "type": "info", "label": field.label, "scope": scope.rawValue, "value": on ? "On" : "Off"]
                        if let help = field.help { f["help"] = help }
                    } else if field.kind != .info, !changeable(field) {
                        f["readOnly"] = true
                        f["readOnlyReason"] = elsewhere
                        f["guarded"] = nil
                    }
                    fields.append(f)
                }
                guard !fields.isEmpty else { continue }
                var item: [String: Any] = ["id": section.id, "title": section.title, "fields": fields]
                if let footer = section.footer { item["footer"] = footer }
                if section.link { item["link"] = true }
                if let summary = section.summary { item["summary"] = summary }
                sections.append(item)
            }
            if !sections.isEmpty { pages.append(["id": page.id, "title": page.title, "sections": sections]) }
        }
        let manifest: [String: Any] = ["version": SettingsManifest.version, "pages": pages]
        // What can be changed from another device first, then everything shown: a status line that
        // moves by itself is sent again but doesn't refuse an edit.
        let values = pages.flatMap { ($0["sections"] as? [[String: Any]] ?? []).flatMap { $0["fields"] as? [[String: Any]] ?? [] } }
            .filter { $0["type"] as? String != "info" && $0["readOnly"] as? Bool != true }
            .map { ["key": $0["key"] ?? "", "value": $0["value"] ?? NSNull()] }
        let revision = ClusterCrypto.hashHex(ClusterBundles.text(["values": values])).prefix(12) + "-" + ClusterCrypto.hashHex(ClusterBundles.text(manifest)).prefix(11)
        return (String(revision), manifest)
    }

    /// Whether two revisions of a device's settings have the same changeable values (the part before "-").
    static func sameValues(_ a: Any?, _ b: String) -> Bool {
        guard let a = a as? String else { return false }
        return a.split(separator: "-").first == b.split(separator: "-").first
    }

    /// What another device may change here: this Mac's own settings, except its connection, paths,
    /// private data and keys.
    static func changeable(_ field: SettingsField) -> Bool {
        guard let scope = ClusterSettingScope.of(field.key), scope == .device || scope == .deviceSeeded else { return false }
        return field.access == .anywhere && !field.guarded && field.key != "revokePairingTickets"
    }

    static func runCommand(_ command: [String: Any], _ s: AppSettings) async -> [String: Any] {
        do {
            if let backend = command["verify"] as? String {
                checkBackend(backend)
                return ["result": ["message": "Checking."]]
            }
            let fields = Dictionary(SettingsManifest.pages(s, local: false).flatMap { $0.sections.flatMap(\.fields) }.map { ($0.key, $0) }, uniquingKeysWith: { a, _ in a })
            let keys = (command["changes"] as? [String: Any]).map { Array($0.keys) } ?? [command["action"] as? String ?? ""]
            if let key = keys.first(where: { fields[$0].map(changeable) != true }) {
                throw SettingsManifestError(status: 422, message: "Change \(fields[key]?.label ?? "this") on \(SettingsManifest.displayName).")
            }
            if let changes = command["changes"] as? [String: Any] {
                guard sameValues(command["revision"], ownSettings(s).revision) else {
                    throw SettingsManifestError(status: 409, message: "Settings changed on another device. They've been reloaded; try again.")
                }
                try SettingsManifest.apply(changes, settings: s, local: false)
                return ["result": [String: Any]()]
            }
            return ["result": try await SettingsManifest.runAction(keys[0], settings: s)]
        } catch {
            let e = failure(error)
            return ["error": e.message, "status": e.status, "fields": e.fields]
        }
    }
}
#else
/// Standalone `swiftc` test binaries have no cluster module; they behave as one device.
@MainActor
enum ClusterSettings {
    nonisolated static func announce() {}
    static var isClustered: Bool { false }
    static var followsCoordinator: Bool { false }
    static var confirmOwner: (String) async -> Bool = { _ in false }
    static func start(_ s: AppSettings = .shared) {}
    static func stamp() -> String? { nil }
    static func decorate(_ object: [String: Any], _ s: AppSettings, local: Bool) -> [String: Any] { object }
    static func perform(_ json: [String: Any], _ s: AppSettings, local: Bool) async throws -> [String: Any]? { nil }
    static func prepare(_ changes: [String: Any], approvals: Any?, _ s: AppSettings, local: Bool) async throws -> (() throws -> Void)? { nil }
    static func configRefusal(_ keys: [String]) -> String? { nil }
    static func isThisDevice(_ id: String) -> Bool { false }
    static func manifest(device id: String) throws -> [String: Any] { throw SettingsManifestError(status: 404, message: "There's no other device here.") }
    static func handle(device id: String, _ json: [String: Any]) async throws -> [String: Any] { try manifest(device: id) }
}
#endif
