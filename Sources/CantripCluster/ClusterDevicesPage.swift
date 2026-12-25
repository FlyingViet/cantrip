import Foundation

// The Devices page (design section 19.4) as settings-manifest sections, so every client draws it
// with the fields it already has. Mirrors devicesPage.ts; both are checked against
// Tests/Fixtures/cluster/devices-page.json.

/// A bundle an owner's tap signs along with the approval: agent policy, tool servers, skills.
public struct ClusterShareItem: Codable, Equatable, Sendable {
    public var key: String
    public var label: String
    public var value: String
    public var revision: Int
    public init(key: String, label: String, value: String, revision: Int) {
        self.key = key
        self.label = label
        self.value = value
        self.revision = revision
    }

    public var json: [String: Any] { ["key": key, "label": label, "value": value, "revision": revision] }
}

public struct DevicesView: Codable {
    public struct Disk: Codable { public var totalGB: Double?; public var freeGB: Double? }
    public struct Docker: Codable { public var engine: String? }
    public struct Probe: Codable {
        public var os: String?
        public var osVersion: String?
        public var arch: String?
        public var cores: Int?
        public var totalRamGB: Double?
        public var freeRamGB: Double?
        public var disk: Disk?
        public var gpu: String?
        public var xcode: [String]?
        public var simulatorRuntimes: [String]?
        public var toolchain: [String]?
        public var docker: Docker?
        public var pendingManualSteps: [String]?
        public var build: String?
    }
    public struct Upgrade: Codable {
        /// What an owner's tap signs to start one, and the build it names.
        public var offer: ClusterShareItem?
        public var build: String?
        /// The last rollout, open or not.
        public var rollout: ClusterUpgrade?
        public init(offer: ClusterShareItem? = nil, build: String? = nil, rollout: ClusterUpgrade? = nil) { (self.offer, self.build, self.rollout) = (offer, build, rollout) }
    }
    /// What happens when the coordinator is lost.
    public struct Succession: Codable {
        public struct Voters: Codable { public var ready, total: Int; public var leads: Bool; public init(ready: Int, total: Int, leads: Bool) { (self.ready, self.total, self.leads) = (ready, total, leads) } }
        /// The device that keeps a copy, and whether it asked for one yet.
        public var standby: String?
        public var copying: Bool?
        /// Voters choose the next coordinator by themselves.
        public var voters: Voters?
    }
    public struct Device: Codable {
        public var id, name, publicKey, tier: String
        public var roles: [String]
        public var state: String
        public var `protocol`: Int
        public var capabilities: [String]
        public var signins: [String: String]
        public var probe: Probe
        public var lastSeen: Int64
        public var settings: Bool
    }
    public struct Request: Codable {
        public var id, name, publicKey, tailnetNode, tier: String
        public var roles: [String]
        public var nonce: String
        public var expiresAt: Int64
    }
    public struct Client: Codable { public var id, name, publicKey: String; public var attested: Bool? }
    public struct Secret: Codable { public var name: String; public var version: Int; public var scope: SecretScope; public var recipients: [String]; public var pending: [String] }
    public struct Audit: Codable { public var seq: Int; public var secret: String; public var version: Int; public var device, job: String; public var at: Int64 }
    public struct Lease: Codable { public var resource, holder, deviceId: String; public var generation: Int; public var expiresAt: Int64 }
    public struct Hold: Codable { public var id, scope, source, reason: String; public var until: Int64? }
    public struct Worker: Codable { public var id, name, state: String; public var gateOffload: Bool }
    public struct Service: Codable {
        public struct Refusal: Codable { public var name, reason: String; public init(name: String, reason: String) { (self.name, self.reason) = (name, reason) } }
        public var name, title, state, detail, device: String
        public var port: Int
        /// Why its address doesn't answer here, or empty.
        public var portProblem: String
        public var requires: [String]
        public var data: ServiceData
        public var copiedAt: Int64
        /// Devices it can move to now, and why the others can't take it.
        public var targets: [String]
        public var refusals: [Refusal]
        public init(_ p: ServicePlacement, _ d: ServiceDefinition, portProblem: String, targets: [String], refusals: [Refusal]) {
            (name, title, state, detail, device) = (p.name, d.title, p.state.rawValue, p.detail, p.deviceId)
            (port, self.portProblem, requires, data, copiedAt, self.targets, self.refusals) = (d.port, portProblem, d.requires, d.data, p.copiedAt, targets, refusals)
        }
    }

    public var name: String
    public var epoch: Int
    public var coordinator: String
    public var recoveryKey: Bool
    /// The host's own window: approvals are signed by this device after Touch ID or Windows Hello.
    public var local: Bool
    public var now: Int64
    public var devices: [Device]
    public var requests: [Request]
    public var approvers: [Client]
    public var approverRequests: [Client]
    /// Paired clients with a key of their own.
    public var clients: [ClusterClient]?
    public var secrets: [Secret]
    public var audit: [Audit]
    public var auditProblem: String
    public var leases: [Lease]
    public var holds: [Hold]
    public var share: [ClusterShareItem]
    /// Whether new tabs start on the best device; nil on a host that can't move tabs (Windows).
    public var autoPlace: Bool?
    public var workers: [Worker]
    /// Nil on a host that has none.
    public var services: [Service]?
    /// Nil on a host with nothing to upgrade to and no rollout yet.
    public var upgrade: Upgrade?
    public var succession: Succession?

    /// Reads the kernel.
    public init(_ k: ClusterKernel, local: Bool, now: Int64, share: [ClusterShareItem], services: [Service] = [], upgrade: Upgrade? = nil, voters: Succession.Voters? = nil) {
        try? k.tick(now)
        name = k.clusterName
        epoch = k.epoch
        coordinator = k.coordinatorId ?? ""
        recoveryKey = k.hasRecoveryKey
        self.local = local
        self.now = now
        devices = k.devices().map { d in
            Device(id: d.id, name: d.name, publicKey: d.publicKey, tier: d.tier.rawValue, roles: d.roles.map(\.rawValue), state: d.state.rawValue,
                   protocol: d.proto, capabilities: d.capabilities, signins: d.signins.mapValues(\.rawValue),
                   probe: ClusterKernel.decode(Probe.self, d.probeJSON) ?? Probe(), lastSeen: d.lastSeen,
                   settings: d.tier == .member && d.id != k.coordinatorId && k.deviceSettings(d.id) != nil)
        }
        requests = k.pendingRequests(now: now).map {
            Request(id: $0.id, name: $0.name, publicKey: $0.publicKey, tailnetNode: $0.tailnetNode, tier: $0.tier.rawValue,
                    roles: $0.requestedRoles.map(\.rawValue), nonce: $0.nonce, expiresAt: $0.expiresAt)
        }
        approvers = k.approvers().map { Client(id: $0.id, name: $0.name, publicKey: $0.publicKey) }
        approverRequests = k.approverRequests(now: now).map { Client(id: $0.id, name: $0.name, publicKey: $0.publicKey, attested: $0.attested) }
        clients = k.clients().filter { $0.revokedAt == nil }
        secrets = k.secretList().map { Secret(name: $0.name, version: $0.version, scope: $0.scope, recipients: $0.recipients, pending: $0.pending) }
        audit = k.auditEntries().suffix(20).reversed().map { Audit(seq: $0.seq, secret: $0.secret, version: $0.version, device: $0.device, job: $0.job, at: $0.at) }
        auditProblem = k.verifyAudit().map { "Entry \($0.seq): \($0.reason)" } ?? ""
        leases = k.leases(now: now).map { Lease(resource: $0.resource, holder: $0.holder, deviceId: $0.deviceId, generation: $0.generation, expiresAt: $0.expiresAt) }
        holds = k.holds(now: now).map { Hold(id: $0.id, scope: $0.scope, source: $0.source, reason: $0.reason, until: $0.until) }
        self.share = share
        self.services = services.isEmpty ? nil : services
        self.upgrade = upgrade?.offer == nil && upgrade?.rollout == nil ? nil : upgrade
        succession = voters.map { Succession(voters: $0) } ?? k.standbyId.map { Succession(standby: $0, copying: k.standbyHeard != nil) } ?? Succession()
        autoPlace = k.autoPlace
        workers = k.attachedWorkers().map { w in
            let offload = (w["gateOffload"] ?? (w["deviceSettings"] as? [String: Any])?["gateOffload"]) as? [String: Any]
            return Worker(id: w["id"] as? String ?? "", name: w["name"] as? String ?? "", state: w["state"] as? String ?? "", gateOffload: offload?["enabled"] as? Bool == true)
        }
    }
}

public enum ClusterDevicesPage {
    public static let signedReason = "Approve on a paired device."
    public static let backendNames: [(id: String, label: String)] = [("claude", "Claude Code"), ("copilot", "Copilot"), ("codex", "Codex"), ("antigravity", "Antigravity")]
    static let roleNames = ["coordinator": "Coordinator", "runner": "AI sessions", "executor": "Jobs", "service": "Services", "storage": "Storage"]
    static let stateNames = ["ready": "Ready", "canary": "Trial period", "cordoned": "Cordoned", "draining": "Draining", "drained": "Drained"]
    /// A device that can keep a copy and take over says so.
    public static let copyCapability = "kernel-copy"
    static let offlineAfterMs: Int64 = 60_000

    static func ago(_ ms: Int64) -> String {
        let s = max(0, ms / 1000)
        if s < 60 { return "just now" }
        if s < 3600 { return "\(s / 60) min ago" }
        if s < 86_400 { return "\(s / 3600) h ago" }
        return "\(s / 86_400) d ago"
    }

    static func until(_ ms: Int64) -> String {
        let m = max(1, Int64((Double(ms) / 60_000).rounded(.up)))
        return m < 60 ? "\(m) min" : "\(m / 60) h \(m % 60) min"
    }

    static func num(_ v: Double) -> String {
        let r = (v * 10).rounded() / 10
        return r == r.rounded() ? String(Int(r)) : String(r)
    }

    static func plural(_ n: Int, _ one: String) -> String { "\(n) \(one)\(n == 1 ? "" : "s")" }

    static func joined(_ parts: [String]) -> String { parts.filter { !$0.isEmpty }.joined(separator: " · ") }

    static func info(_ key: String, _ label: String, _ value: String, tone: String? = nil) -> [String: Any] {
        var f: [String: Any] = ["key": key, "type": "info", "label": label, "value": value]
        if let tone { f["tone"] = tone }
        return f
    }

    static func action(_ key: String, _ label: String, help: String? = nil, confirmation: String? = nil, destructive: Bool = false) -> [String: Any] {
        var f: [String: Any] = ["key": key, "type": "action", "label": label]
        if let help { f["help"] = help }
        if let confirmation { f["confirmation"] = confirmation }
        if destructive { f["destructive"] = true }
        return f
    }

    /// "v1.1.46-16-gff6d04bf" reads as 1.1.46 (16).
    public static func versionTitle(_ build: String) -> String {
        let tag = build.hasPrefix("v") ? String(build.dropFirst()) : build
        guard let m = tag.wholeMatch(of: #/([0-9][0-9.]*)(?:-([0-9]+)-g[0-9a-f]+)?/#) else { return build }
        return m.2.map { "\(m.1) (\($0))" } ?? String(m.1)
    }

    static func upgradeStep(_ d: UpgradeDevice) -> String {
        switch d.step {
        case .waiting: return joined(["Waiting", d.detail])
        case .held: return joined(["Skipped while it is held", d.detail])
        case .offline: return "Offline · upgraded when it is back"
        case .separate: return joined(["Not upgraded this way", d.detail])
        case .fetching: return "Getting the build"
        case .draining: return joined(["Finishing its work", d.detail])
        case .installing: return joined(["Installing", d.detail])
        case .checking: return "Checking the new build"
        case .soaking: return "Trial period"
        case .reverting: return joined(["Going back to \(versionTitle(d.from))", d.detail])
        case .done: return "Upgraded"
        case .failed: return joined(["Not upgraded", d.detail])
        }
    }

    public static func sections(_ v: DevicesView) -> [[String: Any]] {
        func nameOf(_ id: String) -> String { v.devices.first { $0.id == id }?.name ?? id }
        let coordinator = nameOf(v.coordinator)
        func signed(_ key: String, _ label: String, _ payload: [String: Any], help: String? = nil, destructive: Bool = false) -> [String: Any] {
            var f = action(key, label, help: help, destructive: destructive)
            var p = payload
            if v.local {
                p["byHost"] = true
            } else {
                f["readOnly"] = true
                f["readOnlyReason"] = signedReason
            }
            f["signed"] = p
            return f
        }
        let also = v.share.map(\.json)
        var out: [[String: Any]] = []
        func section(_ id: String, _ title: String, _ fields: [[String: Any]], footer: String? = nil, summary: String? = nil, scope: String = "All devices") {
            var s: [String: Any] = ["id": id, "title": title, "fields": fields, "scopeLabel": scope]
            if let footer { s["footer"] = footer }
            if let summary {
                s["link"] = true
                s["summary"] = summary
            }
            out.append(s)
        }

        // Cluster
        var cluster = [
            info("cluster.topology", "Devices", "\(plural(v.devices.count, "device")) · coordinated by \(coordinator)"),
            v.recoveryKey ? info("cluster.recovery", "Recovery key", "Created")
                : info("cluster.recovery", "Recovery key", "Not created. In a terminal on \(coordinator), run: cantrip cluster recovery-key --out FILE", tone: "warning"),
        ]
        let next = v.devices.contains { $0.id != v.coordinator && $0.tier == "member" } ? v.succession : nil
        if let next {
            var text = "The cluster waits for it. Make another device the standby, on its page here", calm = true
            if let voters = next.voters {
                calm = voters.leads && voters.ready == voters.total
                text = !voters.leads ? "Nothing can change until most of the voters answer again"
                    : calm ? "Another device takes over by itself · \(voters.total) voters" : "Another device takes over by itself · only \(voters.ready) of \(voters.total) voters answer"
            } else if let standby = next.standby {
                calm = next.copying == true
                text = calm ? "\(nameOf(standby)) has a copy, and you let it take over" : "\(nameOf(standby)) is going to keep a copy. It hasn't asked for one yet"
            }
            cluster.append(info("cluster.succession", "If \(coordinator) is lost", text, tone: calm ? nil : "warning"))
        }
        if !v.share.isEmpty, v.devices.contains(where: { $0.id != v.coordinator && $0.tier == "member" }) {
            cluster.append(signed("cluster.share", "Share Changes With All Devices", ["kind": "share", "also": also],
                                  help: "Changed on \(coordinator) and not shared yet: \(v.share.map(\.label).joined(separator: ", ")). Other devices keep the last approved version."))
        }
        if let on = v.autoPlace, v.devices.contains(where: { $0.id != v.coordinator && $0.tier == "member" }) {
            cluster.append(info("cluster.autoPlace", "New tabs", on ? "Start on the device with the most room" : "Start on \(coordinator)"))
            cluster.append(on ? action("cluster.autoPlace.off", "Start New Tabs on \(coordinator)")
                : action("cluster.autoPlace.on", "Choose a Device for New Tabs", help: "A new tab in a Git project starts on the device with the most free memory and room. Private tabs, Home and its tabs stay, and a device running a benchmark gets none."))
        }
        section("cluster", v.name, cluster)

        // Upgrade
        if let u = v.upgrade {
            var fields: [[String: Any]] = []
            if let r = u.rollout {
                let to = versionTitle(r.build.id), state: String
                switch r.state {
                case .running: state = "Upgrading to \(to)"
                case .paused: state = joined(["Paused", r.reason])
                case .done: state = "Finished · \(to)"
                case .aborted: state = "Stopped · \(to)"
                }
                fields.append(info("cluster.upgrade.status", "Status", state, tone: r.state == .paused ? "warning" : nil))
                if r.isOpen {
                    for d in v.devices {
                        guard let step = r.devices[d.id] else { continue }
                        fields.append(info("cluster.upgrade.device.\(d.id)", d.name, upgradeStep(step), tone: [.held, .failed, .reverting].contains(step.step) ? "warning" : nil))
                    }
                    if r.state == .running { fields.append(action("cluster.upgradePause", "Pause Upgrade", help: "No other device starts. One that is restarting finishes.")) }
                    else { fields.append(action("cluster.upgradeResume", "Resume Upgrade", help: "A device that failed is tried again.")) }
                    fields.append(action("cluster.upgradeAbort", "Stop Upgrade", confirmation: "Devices that already have \(to) keep it. The others stay as they are.", destructive: true))
                }
            }
            if let offer = u.offer, u.rollout?.isOpen != true {
                let to = versionTitle(u.build ?? "")
                fields.append(signed("cluster.upgrade", "Upgrade All Devices to \(to)…", ["kind": "share", "also": [offer.json]],
                                     help: "One device at a time, \(coordinator) last. Each finishes its work first and goes back by itself if \(to) doesn't work there. Devices under a hold wait."))
            }
            section("upgrade", "Upgrade", fields)
        }

        // Join requests
        if !v.requests.isEmpty {
            var fields: [[String: Any]] = []
            for r in v.requests {
                let kind = r.tier == "linux-member" ? "Linux member" : "Full member"
                let roles = r.roles.map { roleNames[$0] ?? $0 }.joined(separator: ", ")
                fields.append(info("cluster.request.\(r.id)", r.name, "\(kind) · \(roles) · \(r.tailnetNode.isEmpty ? "shows a code to type in" : "verified by Tailscale") · expires in \(until(r.expiresAt - v.now))"))
                fields.append(signed("cluster.approve.\(r.id)", "Approve \(r.name)…", [
                    "kind": "join", "requestId": r.id, "name": r.name, "publicKey": r.publicKey, "tailnetNode": r.tailnetNode, "tier": r.tier,
                    "roles": r.roles.sorted(), "nonce": r.nonce, "expiresAt": r.expiresAt, "needsCode": r.tailnetNode.isEmpty,
                    "also": r.tier == "member" ? also : [],
                ]))
                fields.append(action("cluster.refuse.\(r.id)", "Refuse \(r.name)", confirmation: "\(r.name) has to ask again to join.", destructive: true))
            }
            section("joinRequests", "Join requests", fields, footer: "Nothing joins without an approval.")
        }

        // Members
        for d in v.devices {
            let p = d.probe
            let isCoordinator = d.id == v.coordinator
            let linux = d.tier == "linux-member"
            let offline = !isCoordinator && v.now - d.lastSeen > offlineAfterMs
            let state = offline ? "Offline" : stateNames[d.state] ?? d.state
            let roles = d.roles.filter { $0 != "coordinator" || isCoordinator }.map { roleNames[$0] ?? $0 }.joined(separator: ", ")
            let ready = d.state == "ready" && !offline
            let id = d.id
            var f = [
                info("cluster.\(id).state", "Status", offline ? "Offline · last seen \(ago(v.now - d.lastSeen))"
                    : d.state == "cordoned" || d.state == "drained" ? "\(state) · takes no new work" : state, tone: offline ? "warning" : nil),
                info("cluster.\(id).roles", "Does", roles.isEmpty ? "Nothing yet" : roles),
            ]
            if let build = p.build, !build.isEmpty { f.append(info("cluster.\(id).version", "Version", versionTitle(build))) }
            if let arch = p.arch, !arch.isEmpty {
                let os = "\(p.os ?? "") \(p.osVersion ?? "")".trimmingCharacters(in: .whitespaces)
                f.append(info("cluster.\(id).system", "System", joined([os, arch, (p.cores ?? 0) > 0 ? "\(p.cores!) cores" : ""])))
            }
            if let total = p.totalRamGB, total > 0 { f.append(info("cluster.\(id).memory", "Memory", "\(num(p.freeRamGB ?? 0)) of \(num(total)) GB free")) }
            if let total = p.disk?.totalGB, total > 0 { f.append(info("cluster.\(id).disk", "Disk", "\(num(p.disk?.freeGB ?? 0)) of \(num(total)) GB free")) }
            if let gpu = p.gpu, !gpu.isEmpty { f.append(info("cluster.\(id).gpu", "GPU", gpu)) }
            if let x = p.xcode, !x.isEmpty { f.append(info("cluster.\(id).xcode", "Xcode", x.joined(separator: ", "))) }
            if let x = p.simulatorRuntimes, !x.isEmpty { f.append(info("cluster.\(id).simulators", "Simulator runtimes", x.joined(separator: ", "))) }
            if let x = p.toolchain, !x.isEmpty { f.append(info("cluster.\(id).toolchain", "Build tools", x.joined(separator: ", "))) }
            if let e = p.docker?.engine, !e.isEmpty { f.append(info("cluster.\(id).docker", "Docker", e)) }
            f.append(info("cluster.\(id).capabilities", "Capabilities", d.capabilities.isEmpty ? "Not checked yet" : d.capabilities.joined(separator: ", ")))
            if linux {
                f.append(info("cluster.\(id).signins", "AI sign-ins", "None. Linux members take no AI sessions."))
            } else {
                for b in backendNames {
                    let s = d.signins[b.id] ?? "unknown"
                    let text: String
                    switch s {
                    case "verified": text = ready ? "Signed in · takes sessions" : "Signed in · not taking sessions now"
                    case "expired": text = "Expired · sign in again on \(d.name)"
                    case "signed-out": text = "Not signed in · sign in on \(d.name) to take sessions"
                    default: text = "Not checked · takes no sessions"
                    }
                    f.append(info("cluster.\(id).signin.\(b.id)", b.label, text, tone: s == "expired" ? "warning" : nil))
                    f.append(action("cluster.verify.\(id).\(b.id)", "Check \(b.label) Sign-In"))
                }
            }
            for (i, step) in (p.pendingManualSteps ?? []).enumerated() { f.append(info("cluster.\(id).step.\(i)", "Needs you", step, tone: "warning")) }
            if d.settings {
                var open = action("cluster.settings.\(id)", "Settings on \(d.name)")
                open["device"] = id
                f.append(open)
            }
            f.append(action("cluster.check.\(id)", "Check Again", help: "Reads the system, tools and sign-ins on the device again."))
            if d.state == "ready" || d.state == "canary" { f.append(action("cluster.cordon.\(id)", "Cordon", help: "No new work goes to it. Running work continues.")) }
            if d.state == "cordoned" || d.state == "drained" { f.append(action("cluster.uncordon.\(id)", "Uncordon", help: "Takes new work again.")) }
            if d.state != "draining", d.state != "drained" {
                f.append(action("cluster.drain.\(id)", "Drain", help: "Stops new work, lets running work finish and brings its tabs home.",
                                confirmation: "Work still running on \(d.name) after 10 minutes is cancelled."))
            }
            if !isCoordinator, let next, next.voters == nil, d.tier == "member", id == next.standby || d.capabilities.contains(copyCapability) {
                var f2 = id == next.standby ? signed("cluster.standbyOff", "Stop Keeping a Copy…", ["kind": "standbyOff", "name": d.name, "host": coordinator])
                    : signed("cluster.standby.\(id)", "Make \(d.name) the Standby…", ["kind": "standby", "name": d.name, "host": coordinator],
                             help: "It keeps a copy of the cluster's records and can take over from \(coordinator) when you say so.")
                // Without `signed` no phone offers to approve it: only this device's own window can.
                if !v.local { (f2["signed"], f2["readOnlyReason"]) = (nil, "Do this once on \(coordinator).") }
                f.append(f2)
            }
            if !isCoordinator {
                func removal(_ lost: Bool) -> [String: Any] { ["kind": "remove", "deviceId": id, "name": d.name, "publicKey": d.publicKey, "epoch": v.epoch, "lost": lost] }
                f.append(signed("cluster.remove.\(id)", "Remove \(d.name)…", removal(false), destructive: true))
                f.append(signed("cluster.removeLost.\(id)", "Remove as Lost or Stolen…", removal(true), destructive: true))
            }
            section("member.\(id)", d.name, f, summary: joined([state, versionTitle(p.build ?? ""), linux ? "Linux member" : "", roles]), scope: d.name)
        }

        // Services
        for s in v.services ?? [] {
            let id = "cluster.service.\(s.name)", on = s.device.isEmpty ? "" : nameOf(s.device)
            let state: String
            switch s.state {
            case "running": state = "Running on \(on)"
            case "starting": state = "Starting on \(on)"
            case "moving": state = "Moving"
            case "off": state = "Stopped"
            case "no-host": state = "No eligible host"
            default: state = "Waiting for a device"
            }
            let bound = s.data.kind == .device
            var f = [
                info("\(id).status", "Status", s.state == "no-host" ? s.detail : joined([state, s.detail]), tone: s.state == "no-host" || (s.state != "moving" && !s.detail.isEmpty) ? "warning" : nil),
                info("\(id).runsOn", "Runs on", bound ? "Only \(nameOf(s.data.device ?? "")), which keeps its data" : s.requires.isEmpty ? "Any device" : "Any device with \(s.requires.joined(separator: ", "))"),
                info("\(id).address", "Address", s.portProblem.isEmpty ? "Port \(s.port) on \(coordinator), wherever it runs" : s.portProblem, tone: s.portProblem.isEmpty ? nil : "error"),
            ]
            switch s.data.kind {
            case .none: break
            case .shared: f.append(info("\(id).data", "Data", "In \((s.data.paths ?? []).joined(separator: ", ")), which each device needs"))
            case .folder:
                let copied = s.copiedAt > 0 && s.device != v.coordinator ? "Copied to \(coordinator) \(ago(v.now - s.copiedAt)). If \(on.isEmpty ? "its device" : on) fails, later changes are lost." : ""
                f.append(info("\(id).data", "Data", joined(["\(s.data.path ?? "") moves with it", copied])))
            case .device: f.append(info("\(id).data", "Data", "Never leaves \(nameOf(s.data.device ?? ""))"))
            }
            for r in s.refusals { f.append(info("\(id).not.\(r.name)", "Not on \(r.name)", "It \(r.reason)")) }
            if s.state != "off", s.state != "moving" {
                for t in s.targets { f.append(action("cluster.serviceMove.\(s.name).\(t)", "Move to \(nameOf(t))", confirmation: "\(s.title) pauses for a moment while it moves.")) }
                if !s.device.isEmpty { f.append(action("cluster.serviceRestart.\(s.name)", "Restart")) }
                f.append(action("cluster.serviceStop.\(s.name)", "Stop", confirmation: "\(s.title) stays stopped until you start it.", destructive: true))
            }
            if s.state == "off" { f.append(action("cluster.serviceStart.\(s.name)", "Start")) }
            section("service.\(s.name)", s.title, f, summary: state)
        }

        // Approvers
        var approvers: [[String: Any]] = []
        for a in v.approvers {
            approvers.append(info("cluster.approver.\(a.id)", a.name, "Can approve · key \(ClusterCrypto.fingerprint(a.publicKey))"))
            approvers.append(signed("cluster.revoke.\(a.id)", "Stop \(a.name) From Approving…", ["kind": "revoke", "id": a.id, "name": a.name, "publicKey": a.publicKey, "epoch": v.epoch], destructive: true))
        }
        for a in v.approverRequests {
            approvers.append(info("cluster.waiting.\(a.id)", a.name, "\(a.attested == true ? "" : "Unverified · ")Asks to approve · key \(ClusterCrypto.fingerprint(a.publicKey)). Check that it shows the same key.", tone: "warning"))
            var trust = action("cluster.trust.\(a.id)", "Let \(a.name) Approve…")
            if !v.local {
                trust["readOnly"] = true
                trust["readOnlyReason"] = "Confirm this once on \(coordinator)."
            }
            approvers.append(trust)
        }
        if !v.local { approvers.append(signed("cluster.enroll", "Use This Device to Approve…", ["kind": "enroll", "host": coordinator])) }
        if !approvers.isEmpty {
            section("approvers", "Who can approve", approvers, footer: "\(coordinator) can always approve. Another device signs with its own Face ID, Touch ID or Windows Hello key.")
        }

        // Paired clients
        if let clients = v.clients, !clients.isEmpty {
            section("clients", "Paired devices", clients.flatMap { c -> [[String: Any]] in
                let reach = c.main ? "Reaches every device" : "Reaches \(c.via.map { nameOf($0.member) }.joined(separator: ", "))"
                return [info("cluster.client.\(c.id)", c.name, "\(reach) · paired \(ago(v.now - c.createdAt)) · key \(ClusterCrypto.fingerprint(c.publicKey))"),
                        signed("cluster.unpair.\(c.id)", "Remove \(c.name)…", ["kind": "revoke", "id": c.id, "name": c.name, "publicKey": c.publicKey, "epoch": v.epoch],
                               help: "It can't connect any more. A device that hasn't been opened since the last update has to pair again; the others stay connected.", destructive: true)]
            }, footer: "These stay connected when another device takes over from \(coordinator).")
        }

        // Secrets
        if !v.secrets.isEmpty || !v.audit.isEmpty {
            func scopeText(_ s: SecretScope) -> String {
                let text = joined([s.allMembers == true ? "All full members" : "",
                                   (s.roles ?? []).isEmpty ? "" : "Devices with \(s.roles!.joined(separator: ", "))",
                                   (s.devices ?? []).isEmpty ? "" : "Only \(s.devices!.map(nameOf).joined(separator: ", "))"])
                return text.isEmpty ? "No device" : text
            }
            section("secrets", "Secrets", v.secrets.map { s in
                info("cluster.secret.\(s.name)", s.name, "\(scopeText(s.scope)) · version \(s.version)\(s.pending.isEmpty ? "" : " · waiting for \(s.pending.map(nameOf).joined(separator: ", "))")")
            }, footer: "Names and scopes only. Values never leave the sealed store except to a job on a device in scope.")
            section("secretAudit", "Secret use",
                    [v.auditProblem.isEmpty ? info("cluster.audit.state", "Record", "Complete and unedited") : info("cluster.audit.state", "Record", v.auditProblem, tone: "error")]
                        + v.audit.map { info("cluster.audit.\($0.seq)", $0.secret, "version \($0.version) · \(nameOf($0.device)) · \($0.job) · \(ago(v.now - $0.at))") },
                    summary: v.auditProblem.isEmpty ? plural(v.audit.count, "recent use") : "Problem found")
        }

        // Leases and holds
        var work: [[String: Any]] = []
        for l in v.leases {
            work.append(info("cluster.lease.\(l.resource)", l.resource, "Held by \(l.holder) on \(nameOf(l.deviceId)) · generation \(l.generation) · \(until(l.expiresAt - v.now)) left"))
            work.append(action("cluster.breakLease.\(l.resource)", "Break Lease on \(l.resource)",
                               confirmation: "\(l.holder) loses it now, and anything it does with it afterwards is refused.", destructive: true))
        }
        for h in v.holds {
            let scope = h.scope == "cluster" ? "All devices" : h.scope == "role:coordinator" ? "The coordinator" : nameOf(String(h.scope.dropFirst("device:".count)))
            work.append(info("cluster.hold.\(h.id)", "Deploy hold", "\(scope) · \(h.reason) · set by \(h.source)\(h.until.map { " · \(until($0 - v.now)) left" } ?? "")"))
            work.append(action("cluster.liftHold.\(h.id)", "Lift Hold", confirmation: "Updates and restarts it was stopping can go ahead."))
        }
        if !work.isEmpty { section("leases", "Leases and holds", work) }

        // Workers without Cantrip
        if !v.workers.isEmpty {
            section("workers", "Workers without Cantrip", v.workers.map {
                info("cluster.worker.\($0.id)", $0.name, "\($0.state == "cordoned" ? "Cordoned" : "Ready") · gate offload \($0.gateOffload ? "on" : "off")")
            }, footer: "From workers.json. Gate offload stays as you set it.")
        }
        return out
    }
}
