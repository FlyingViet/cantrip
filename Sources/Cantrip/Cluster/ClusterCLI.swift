import Foundation
import LocalAuthentication
#if canImport(CantripCluster)
import CantripCluster
#endif

/// `cantrip cluster ...` on the macOS host (design section 10.6). Works on the local kernel file,
/// so it needs no running host and starts nothing. With no kernel only `status` and `migrate`
/// answer, and no file is created.
enum ClusterCLI {
    static let usage = """
    Usage: cantrip cluster <command>
      status [--json]                         Devices, roles, probe, sign-ins, secrets (names), leases and holds
      join <address>                          Ask another device's cluster to take this Mac (shows a code; its owner approves)
      leave                                   Erase this Mac's membership and cluster key
      approve <request> [--code C] [--roles r,..]  Admit a device (owner, at an interactive console only)
      cordon | uncordon <device>              Stop or resume new placements
      drain <device> [--deadline 10m]         No new work; running work finishes or is cancelled by the deadline
      auto-place [on|off]                     Start new tabs on the device with the most room (off by default)
      memory [--json]                         What agent programs take on this Mac, against the time before tabs moved away
      remove <device> [--lost]                Revoke the device's key (owner, at a console)
      recovery-key --out <file>               Create the offline recovery key (never printed)
      hold add --scope cluster|device:<id>|role:coordinator --reason R [--for 2h] | hold lift <id> | hold
      lease acquire <resource> [--holder H] [--ttl 30m] | lease check <resource> <generation> | lease release <resource> <generation> | lease
      service                                 Services that follow health, and where each runs
      service add <name> --title T --port P [--data folder:DIR|shared:DIR,..|device:ID] [--requires cap,..] [--env K=V ..]
                  [--cwd DIR] [--health /path] [--ram GB] -- <program> [args, {port} is the port to listen on]
      service remove <name>                   Both change the draft; "Share Changes With All Devices" in Settings puts it to use
      standby [<device> | off]                Keep a copy on another device, which can take over when you say so (owner, at a console)
      promote [<device>]                      Take over from an offline main device, or with voters gracefully hand leadership over (owner, at a console)
      voters                                  Which devices keep the cluster's records together, and whether all of them do
      voters add <device>.. [--replace <old>] Three or five devices that choose the next main device by themselves (owner, at a console)
      voters remove <device>.. | off          With fewer than three, one device keeps the records again
      voters preferred [<device> | off]       Preferred primary for automatic failback once healthy and caught up (owner, at a console)
      home-copy [on | off]                    Keep Home's conversation, tasks and memory on every main device, sealed on storage-only ones (owner, at a console)
      share-tools [<server>,.. | none]        Let the other devices' tabs use these private tool servers on the main device (owner, at a console)
      measure [--since <token>]               For a benchmark's script, on the device it runs on. Before a run: a token, or 3 while this is the
                                              main device. After it, with that token: 4 when the main device changed meanwhile
      snapshot [show <id> | forget <id>]      What this device changed alone, after another one had taken over
      upgrade [--device D]                    Give this Mac's build to the other devices, one at a time (owner, at a console)
      upgrade status | pause | resume | abort How it is going; stop before the next device; go on; end it
      secret                                  Secret names, scopes and recipients (values are never shown)
      migrate --dry-run [--json]              What approving a second device would migrate from workers.json
    """

    /// Environment markers that mean an agent, a hook, the sandbox or `secret run` is asking.
    static let agentMarkers = ["CANTRIP_TAB_ID", "CANTRIP_HOOK", "CANTRIP_SANDBOX_MODE", "CANTRIP_SECRET_RUN", "CLAUDECODE", "CANTRIP_REMOTE_API"]

    /// `approve`, `remove` and the recovery key need the owner at an interactive console (design 10.2).
    static func ownerConsoleRefusal(environment: [String: String], stdinIsTTY: Bool, stdoutIsTTY: Bool) -> String? {
        if let marker = agentMarkers.first(where: { !(environment[$0] ?? "").isEmpty }) {
            return "Refused: this command needs the owner at a console, and \(marker) shows it was run by an agent, a hook or the sandbox. Run it yourself in a terminal on the coordinator."
        }
        if !stdinIsTTY || !stdoutIsTTY {
            return "Refused: this command needs an interactive terminal. Run it yourself in a terminal on the coordinator."
        }
        return nil
    }

    static func flag(_ args: [String], _ name: String) -> String? {
        if let i = args.firstIndex(of: name), i + 1 < args.count { return args[i + 1] }
        return args.first { $0.hasPrefix("\(name)=") }.map { String($0.dropFirst(name.count + 1)) }
    }

    static func duration(_ text: String?, _ fallback: Int64) throws -> Int64 {
        guard let text else { return fallback }
        guard let m = text.range(of: "^[0-9]+[smh]?$", options: .regularExpression), m.lowerBound == text.startIndex else {
            throw CantripCLI.Failure(message: "Can't read the duration \"\(text)\". Use 30s, 10m or 2h.")
        }
        let unit = text.last!
        let n = Int64(text.filter(\.isNumber)) ?? 0
        return n * (unit == "h" ? 3_600_000 : unit == "m" ? 60_000 : 1000)
    }

    /// Plan for `workers.json` (design 19.6). Gate offload is copied as is: absent or false stays off.
    static func migrationPlan(_ data: Data?) -> [[String: Any]] {
        guard let data, let file = try? JSONDecoder().decode(FleetConfigFile.self, from: data) else { return [] }
        return migrationPlan(file)
    }

    static func migrationPlan(_ file: FleetConfigFile) -> [[String: Any]] {
        file.workers.map { w in
            var offload: [String: Any] = ["enabled": w.gateOffload?.enabled == true]
            let names = GateFleetDispatcher.protectedProcesses(for: w) // Whoever coordinates next looks for them too.
            if !names.isEmpty { offload["protectedProcesses"] = names }
            if let e = w.gateOffload?.exclusiveLeases { offload["exclusiveLeases"] = e }
            if let m = w.gateOffload?.maxProbeSeconds { offload["maxProbeSeconds"] = m }
            return ["id": w.id, "name": w.displayLabel, "kind": "attached-worker", "state": w.isEnabled ? "ready" : "cordoned",
                    "declaredCapabilities": w.capabilities.sorted(), "os": w.os.rawValue, "arch": w.arch, "maxSlots": w.clampedMaxSlots,
                    "gateOffload": offload]
        }
    }

    static func main(_ arguments: [String]) throws -> Int32 {
        let sub = arguments.first ?? "status"
        let rest = Array(arguments.dropFirst())
        let json = arguments.contains("--json")
        if sub == "help" || sub == "--help" { print(usage); return 0 }
        if sub == "migrate" {
            let plan = migrationPlan(try? Data(contentsOf: FleetConfigFile.defaultURL))
            if json {
                print(String(decoding: try JSONSerialization.data(withJSONObject: plan, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
            } else {
                for e in plan { print("- \(e["name"] ?? ""): registry entry (\(e["state"] ?? "")), gate offload \(((e["gateOffload"] as? [String: Any])?["enabled"] as? Bool) == true ? "on" : "off") (unchanged)") }
                print("workers.json is kept and still read for workers without Cantrip.")
            }
            return 0
        }
        #if canImport(CantripCluster)
        return try run(sub, rest, json: json)
        #else
        print(sub == "status" ? "One device · this Mac holds every role" : "This build has no cluster support.")
        return sub == "status" ? 0 : 1
        #endif
    }

    #if canImport(CantripCluster)
    static func nowMs() -> Int64 { Int64(Date().timeIntervalSince1970 * 1000) }

    static func run(_ sub: String, _ rest: [String], json: Bool) throws -> Int32 {
        let host = ClusterHost.shared
        let positional = rest.enumerated().filter { i, a in !a.hasPrefix("--") && !(i > 0 && rest[i - 1].hasPrefix("--") && !rest[i - 1].contains("=")) }.map(\.element)
        if sub == "join" { return try join(positional.first, name: flag(rest, "--name")) }
        if sub == "leave" { return try leave() }
        host.settleFiles()
        if sub == "measure" {
            let (text, code) = measure(host, ClusterMember.shared.membership, since: flag(rest, "--since"))
            print(text)
            return code
        }
        if sub == "promote" { return try promote(host, to: positional.first) }
        if sub == "snapshot" { return try snapshot(host, positional) }
        guard host.hasCluster, let k = host.openKernel() else {
            if sub == "status", let m = ClusterMember.shared.membership {
                let silent = ClusterReporting.coordinatorIsSilent(lastHeartbeat: m.lastHeartbeat, now: nowMs())
                if json {
                    let body: [String: Any] = ["cluster": true, "clusterId": m.clusterId, "name": m.clusterName, "device": m.deviceId, "coordinator": m.coordinatorId,
                                               "roles": m.roles, "state": m.state, "lastHeartbeat": m.lastHeartbeat, "coordinatorReporting": !silent,
                                               "pendingManualSteps": m.steps.sorted { $0.key < $1.key }.flatMap(\.value)]
                    print(String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
                } else {
                    print("Member of \(m.clusterName) · coordinated by \(m.coordinatorName) · \(m.roles.joined(separator: " ")) · \(m.state)")
                    if silent { print("\(m.coordinatorName) is not reporting · last report \(ClusterReporting.time(m.lastHeartbeat, now: nowMs()))") }
                    for step in m.steps.sorted(by: { $0.key < $1.key }).flatMap(\.value) { print("Needs you: \(step)") }
                }
                return 0
            }
            if sub == "status" {
                let name = Host.current().localizedName ?? "This Mac"
                if json {
                    let body: [String: Any] = ["cluster": false, "protocol": ClusterProtocol.version,
                                               "devices": [["id": "this-device", "name": name, "tier": "member", "state": "ready",
                                                            "roles": DeviceTier.member.allowedRoles.map(\.rawValue)]]]
                    print(String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
                } else {
                    print("One device · \(name) holds every role · protocol \(ClusterProtocol.version)")
                }
                return 0
            }
            throw CantripCLI.Failure(message: "This Mac is not in a cluster. A cluster starts when another device runs `cantrip cluster join <this Mac>` and you approve it.")
        }
        let now = nowMs()
        // The app keeps its own view of the kernel; tell it once this command changed something.
        defer { if !["status", "secret", "secrets"].contains(sub), !(sub == "upgrade" && positional.first == "status") { ClusterSettings.announce() } }
        func requireOwner() throws -> (DeviceRecord, DeviceKeyPair) {
            let env = ProcessInfo.processInfo.environment
            if let refusal = ownerConsoleRefusal(environment: env, stdinIsTTY: isatty(0) == 1, stdoutIsTTY: isatty(1) == 1) {
                throw CantripCLI.Failure(message: refusal, code: 2)
            }
            let key = try host.deviceKey()
            guard let me = k.devices().first(where: { $0.publicKey == key.publicKey }), me.owner else {
                throw CantripCLI.Failure(message: "Refused: this Mac is not an owner device.", code: 2)
            }
            try authenticateOwner("approve a change to your Cantrip cluster")
            return (me, key)
        }
        switch sub {
        case "status":
            try k.tick(now)
            if json {
                print(String(decoding: try JSONSerialization.data(withJSONObject: statusJSON(k, now: now), options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
            } else {
                print(renderStatus(k, now: now))
            }
        case "approve":
            let (me, key) = try requireOwner()
            guard let id = positional.first, let request = k.pendingRequests(now: now).first(where: { $0.id.hasPrefix(id) }) else {
                throw CantripCLI.Failure(message: "No pending join request with that ID. Run `cantrip cluster status` to see requests.")
            }
            let roles = flag(rest, "--roles").map { $0.split(separator: ",").compactMap { ClusterRole(rawValue: String($0)) } } ?? request.requestedRoles
            var code = flag(rest, "--code") ?? ""
            if request.tailnetNode.isEmpty, code.isEmpty {
                print("Type the code shown on \(request.name): ", terminator: "")
                code = readLine()?.trimmingCharacters(in: .whitespaces) ?? ""
            }
            var approval = k.approvalFor(request, signerId: me.id, roles: roles, now: now, code: code)
            approval.signature = ClusterCrypto.sign(try ClusterText.approval(approval), secretKey: key.secretKey)
            // The same approval signs the settings this Mac shares, as a tap on the Devices page does.
            let share = request.tier == .member ? MainActor.assumeIsolated { ClusterSettings.share() } : []
            let signatures = try Dictionary(uniqueKeysWithValues: share.map {
                ($0.key, ClusterCrypto.sign(try ClusterText.setting(key: $0.key, value: $0.value, revision: $0.revision, signerId: me.id), secretKey: key.secretKey))
            })
            let device = try k.admit(approval, now: now)
            MainActor.assumeIsolated {
                ClusterSettings.applyShare(share, signer: me.id, signatures: signatures)
                ClusterSettings.admitted(device.id)
            }
            print("Admitted \(device.name) as \(device.roles.map(\.rawValue).joined(separator: " ")).")
            if !k.hasRecoveryKey { print("Next: create the offline recovery key with `cantrip cluster recovery-key --out <file>` and keep it in your password manager.") }
        case "cordon", "uncordon":
            let d = sub == "cordon" ? try k.cordon(positional.first ?? "") : try k.uncordon(positional.first ?? "")
            print("\(d.name): \(d.state.rawValue)")
        case "auto-place":
            if let word = positional.first {
                guard ["on", "off"].contains(word) else { throw CantripCLI.Failure(message: "Use auto-place on or auto-place off.") }
                try k.setAutoPlace(word == "on")
            }
            print(k.autoPlace ? "On: a new tab in a Git project starts on the device with the most room." : "Off: new tabs start on this device.")
        case "memory":
            let r = AgentMemory.report(AgentMemory.samples(), now: Int(now / 1_000))
            if json {
                var body: [String: Any] = ["swapPeakBytes": r.swapPeak, "hours": r.hours, "placed": r.placed]
                (body["beforeBytesPerTab"], body["bytesPerTab"], body["savedPercent"], body["holds"]) = (r.before, r.now, r.saved, r.holds)
                print(String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
            } else {
                print(AgentMemory.describe(r))
            }
        case "drain":
            let deadline = now + (try duration(flag(rest, "--deadline"), 10 * 60_000))
            let d = try k.drain(positional.first ?? "", deadline: deadline, now: now)
            print("\(d.name): \(d.state.rawValue) · \(k.runningJobs(d.id).count) job(s) running")
        case "remove":
            let (me, key) = try requireOwner()
            guard let target = k.device(positional.first ?? "") else { throw CantripCLI.Failure(message: "No such device.") }
            let lost = rest.contains("--lost")
            let text = try ClusterText.removal(deviceId: target.id, publicKey: target.publicKey, epoch: k.epoch, signerId: me.id, lost: lost)
            let voted = k.wantedVoters.contains(target.id)
            let result = try k.remove(target.id, signerId: me.id, signature: ClusterCrypto.sign(text, secretKey: key.secretKey), lost: lost, now: now)
            print("Removed \(target.name); its key is refused from epoch \(k.epoch).\(result.rotate.isEmpty ? "" : " Rotate at their source: \(result.rotate.map(ClusterClientKeys.secretLabel).joined(separator: ", ")).")")
            if voted { print(k.wantedVoters.isEmpty ? "It was one of three voters, so \(me.name) alone keeps the cluster's records from now on. `cantrip cluster voters add` brings voting back." : "It votes no more.\(k.wantedVoters.count == 4 ? " Add another voter: four survive no more failures than three." : "")") }
        case "recovery-key":
            _ = try requireOwner()
            guard let out = flag(rest, "--out") else { throw CantripCLI.Failure(message: "Give a file: `cantrip cluster recovery-key --out <file>`. The key is never printed.") }
            guard !FileManager.default.fileExists(atPath: out) else { throw CantripCLI.Failure(message: "\(out) already exists.") }
            let rk = ClusterCrypto.generateDeviceKey()
            let body = try JSONSerialization.data(withJSONObject: ["kind": "cantrip-cluster-recovery-key", "clusterId": k.clusterId ?? "",
                                                                   "publicKey": rk.publicKey, "secretKey": rk.secretKey], options: [.sortedKeys])
            FileManager.default.createFile(atPath: out, contents: body, attributes: [.posixPermissions: 0o600])
            try k.addRecoveryKey(rk.publicKey, now: now)
            print("Wrote the recovery key to \(out). Move it into your password manager, then delete the file.")
        case "hold":
            switch positional.first {
            case "add":
                let until = try flag(rest, "--for").map { now + (try duration($0, 0)) }
                let h = try k.setHold(scope: flag(rest, "--scope") ?? "cluster", source: flag(rest, "--source") ?? "person",
                                      reason: flag(rest, "--reason") ?? "held", until: until)
                print("Hold \(h.id) on \(h.scope)")
            case "lift":
                try k.liftHold(positional.dropFirst().first ?? "")
                print("Lifted.")
            default:
                for h in k.holds(now: now) { print("\(h.id)  \(h.scope)  \(h.reason)  from \(h.source)") }
            }
        case "lease":
            let resource = positional.dropFirst().first ?? ""
            switch positional.first {
            case "acquire":
                let me = k.devices().first { $0.publicKey == (try? host.deviceKey())?.publicKey }
                switch try k.acquireLease(resource, holder: flag(rest, "--holder") ?? "cli-\(getpid())", deviceId: me?.id ?? "this-device",
                                          ttlMs: try duration(flag(rest, "--ttl"), 30 * 60_000), now: now) {
                case .granted(let g): print("granted \(g.resource) generation \(g.generation)")
                case .held(let h): print("held by \(h.holder) on \(h.deviceId) (generation \(h.generation))"); return 3
                }
            case "check":
                try k.checkLease(resource, generation: Int(positional.dropFirst(2).first ?? "") ?? -1, now: now)
                print("Current.")
            case "release":
                try k.releaseLease(resource, generation: Int(positional.dropFirst(2).first ?? "") ?? -1)
                print("Released.")
            default:
                for l in k.leases(now: now) { print("\(l.resource)  \(l.holder) on \(l.deviceId)  generation \(l.generation)") }
            }
        case "service", "services":
            let bundles = ClusterBundles(), file = bundles.servicesFile
            guard let verb = rest.first(where: { $0 != "--json" }), verb != "list" else {
                let known = k.serviceRegistry(), draft = try draftServices(file), names = Dictionary(uniqueKeysWithValues: k.devices().map { ($0.id, $0.name) })
                for s in k.services() { print("\(s.name)  \(s.state.rawValue)\(s.deviceId.isEmpty ? "" : " on \(names[s.deviceId] ?? s.deviceId)")\(known[s.name].map { "  port \($0.port)" } ?? "")\(s.detail.isEmpty ? "" : "  \(s.detail)")") }
                if draft != known, !draft.isEmpty || !known.isEmpty { print("The draft differs from what runs. Approve it in Settings › Devices with “Share Changes With All Devices”.") }
                return 0
            }
            let all = try editServices(draftServices(file), verb, Array(rest.drop { $0 != verb }.dropFirst()))
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            let data = try encoder.encode(all)
            if let problem = bundles.serviceProblem(String(decoding: data, as: UTF8.self)) { throw CantripCLI.Failure(message: problem) }
            try PrivateFile.write(data, to: file)
            print("Saved the draft. Nothing changed yet: approve it in Settings › Devices with “Share Changes With All Devices”.")
        case "upgrade":
            return try upgrade(k, positional.first, only: flag(rest, "--device"), json: json, now: now, requireOwner)
        case "home-copy":
            return try homeCopy(host, k, positional.first, json: json, now: now, requireOwner)
        case "share-tools":
            if let word = positional.first {
                let names = word == "none" ? [] : word.split(separator: ",").map(String.init), known = Set((MCPRegistry.load()?.servers ?? []).map { $0.name.lowercased() })
                if let unknown = names.first(where: { !known.contains($0.lowercased()) }) { throw CantripCLI.Failure(message: "There is no tool server \(unknown) on this device.") }
                if let no = names.first(where: { ClusterKernel.neverShared.contains($0.lowercased()) }) { throw CantripCLI.Failure(message: "\(no) can't be shared with other devices.") }
                _ = try requireOwner()
                try k.setSharedPrivateServers(names)
            }
            let all = k.sharedPrivateServers
            print(all.isEmpty ? "No private tool server is shared: tabs on other devices can't use them." : "Shared inside this cluster, running here: \(all.joined(separator: ", ")). Another device gets the list once you choose \"Share Changes With All Devices\" in Settings.")
        case "standby":
            return try standby(k, positional.first, now: now, requireOwner)
        case "voters":
            return try voters(host, k, rest, now: now, requireOwner)
        case "secret", "secrets":
            for s in k.secretList() { print("\(s.name)  v\(s.version)  \(s.recipients.joined(separator: " "))\(s.pending.isEmpty ? "" : "  waiting: \(s.pending.joined(separator: " "))")") }
        default:
            print(usage)
            return 1
        }
        return 0
    }

    /// Whether a measured run may start here, or was left alone. Home goes on at once where it lands, so a run that a takeover
    /// overlapped is measured again, and none starts while the agents work on this device.
    static func measure(_ host: ClusterHost, _ member: ClusterMember.Membership?, since: String?) -> (String, Int32) {
        var token = "none", leads = false
        if host.hasCluster, let k = host.openKernel() {
            token = "\(k.coordinatorEpoch):\(k.coordinatorId ?? "")"
            leads = k.devices().contains { $0.tier == .member && $0.state != .removed && $0.id != k.coordinatorId }
        } else if let m = member { token = "\(m.coordinatorEpoch ?? 1):\(m.coordinatorId)" }
        if let since { return since == token ? ("undisturbed", 0) : ("The cluster's main device changed during this run: measure it again.", 4) }
        return leads ? ("This is the cluster's main device now: no measured run starts here.", 3) : (token, 0)
    }

    private static func ago(_ at: Int64, _ now: Int64) -> String { now - at < 60_000 ? "\(max(0, now - at) / 1_000) s ago" : "\((now - at) / 60_000) min ago" }

    static func homeCopy(_ host: ClusterHost, _ k: ClusterKernel, _ word: String?, json: Bool, now: Int64, _ requireOwner: () throws -> (DeviceRecord, DeviceKeyPair)) throws -> Int32 {
        if let word {
            guard ["on", "off"].contains(word) else { throw CantripCLI.Failure(message: "Use home-copy on or home-copy off.") }
            _ = try requireOwner()
            if word == "on", !k.homeCopy { try k.setHomeCopy(true) } else if word == "off" { try k.setHomeCopy(false) }
        }
        let status = try PrivateFile.read(HomeCopyFeed.Status.self, from: host.folder.appendingPathComponent("home-copy-status.json"))
        if json {
            var body = try status.map { try JSONSerialization.jsonObject(with: JSONEncoder().encode($0)) as? [String: Any] ?? [:] } ?? [:]
            body["on"] = k.homeCopy
            print(String(decoding: try JSONSerialization.data(withJSONObject: body, options: [.prettyPrinted, .sortedKeys]), as: UTF8.self))
            return 0
        }
        guard k.homeCopy else { print("Off: Home's conversation, tasks and memory are on this device only."); return 0 }
        guard let status else { print("On. The first copy is being made."); return 0 }
        print("On: \(status.bytes / 1_000_000) MB, \(status.whole ? "whole" : "being made").")
        for r in status.receivers {
            let behind = r.log == status.log ? max(0, status.head - r.n) : status.head
            print("  \(r.name): \(behind == 0 ? "has everything" : "\(behind) change(s) behind"), asked \(ago(Int64(r.at * 1_000), now))\(r.opens ? "" : ", sealed: it can't read it")")
        }
        for d in k.devices() where d.id != k.coordinatorId && d.state != .removed && HomeCopyFeed.mayKeep(d) && !status.receivers.contains(where: { $0.id == d.id }) { print("  \(d.name): hasn't asked for it yet") }
        for path in status.tooLarge { print("  Too large to copy: \(path)") }
        return 0
    }

    static func standby(_ k: ClusterKernel, _ target: String?, now: Int64, _ requireOwner: () throws -> (DeviceRecord, DeviceKeyPair)) throws -> Int32 {
        guard let target else {
            guard let d = k.standbyId.flatMap(k.device) else { print("No standby. If this device is lost, the cluster waits for it. Choose one with `cantrip cluster standby <device>`."); return 0 }
            let head = k.logHead?.seq ?? 0
            print("\(d.name) keeps a copy: \(k.standbyHeard.map { "asked \(ago($0.at, now)), \(max(0, head - $0.seq)) change(s) behind" } ?? "it hasn't asked for one yet").")
            return 0
        }
        guard target == "off" || k.device(target) != nil else { throw CantripCLI.Failure(message: "No such device.") }
        if let d = k.device(target), !d.capabilities.contains(StandbyFeed.capability) { throw CantripCLI.Failure(message: "Update Cantrip on \(d.name) first: its version can't keep a copy.") }
        let (me, key) = try requireOwner()
        guard target != "off", let d = k.device(target) else {
            try k.setStandby(nil)
            print("No device keeps a copy any more.")
            return 0
        }
        try k.chooseStandby(d.id, me: me.id) { ClusterCrypto.sign($0, secretKey: key.secretKey) }
        print("\(d.name) keeps a copy from now on. If \(me.name) is lost, run `cantrip cluster promote` on \(d.name).")
        let old = k.devices().filter { $0.id != d.id && $0.id != me.id && $0.tier == .member && !$0.capabilities.contains(StandbyFeed.capability) }
        if !old.isEmpty { print("These won't follow \(d.name) until Cantrip on them is updated: \(old.map(\.name).joined(separator: ", ")).") }
        return 0
    }

    /// The voters an owner's words ask for. Fewer than three after a removal means none: the coordinator keeps the records alone.
    static func wantedVoters(_ k: ClusterKernel, _ rest: [String]) throws -> [String] {
        let me = k.coordinatorId ?? "", now = k.wantedVoters.isEmpty ? [me] : k.wantedVoters, replaced = flag(rest, "--replace")
        let names = rest.dropFirst().enumerated().filter { i, a in !a.hasPrefix("--") && rest[i] != "--replace" }.map(\.element)
        for id in names + [replaced].compactMap({ $0 }) where k.device(id) == nil { throw CantripCLI.Failure(message: "No such device: \(id).") }
        switch rest.first {
        case "off": return []
        case "add":
            guard !names.isEmpty else { throw CantripCLI.Failure(message: "Name the devices: `cantrip cluster voters add <device> <device>`.") }
            if let replaced, !now.contains(replaced) { throw CantripCLI.Failure(message: "\(replaced) isn't a voter.") }
            let all = now.filter { $0 != replaced } + names.filter { !now.contains($0) }
            // Checked here too, so that the answer comes before a password prompt.
            if let refusal = ClusterKernel.votersRefusal(all.count) { throw CantripCLI.Failure(message: refusal) }
            return all
        case "remove":
            guard let gone = names.first(where: now.contains) else { throw CantripCLI.Failure(message: "Name a voter to remove.") }
            guard !names.contains(me) else { throw CantripCLI.Failure(message: "\(gone) coordinates the cluster now. Replace it once another device does.") }
            let left = now.filter { !names.contains($0) }
            if left.count < 3 { return [] }
            if let refusal = ClusterKernel.votersRefusal(left.count) { throw CantripCLI.Failure(message: refusal) }
            return left
        default: throw CantripCLI.Failure(message: "Use voters, voters add <device>.. [--replace <old>], voters remove <device>.. or voters off.")
        }
    }

    /// Writes down what the owner wants. The app does it, one step at a time.
    static func setVoters(_ k: ClusterKernel, _ ids: [String], me: String, sign: (String) throws -> String) throws {
        for id in ids where id != me {
            guard let d = k.device(id), d.tier == .member, k.voterProblem(d) == nil, !k.successors().contains(where: { $0.deviceId == id }) else { continue }
            var grant = try k.grantFor(id, roles: Array(Set(d.roles + [.coordinator])).sorted(), signerId: me)
            grant.signature = try sign(ClusterText.roleGrant(grant, clusterId: k.clusterId ?? ""))
            try k.grantRoles(grant)
        }
        try k.wantVoters(ids)
        // The first that may take over also has the tabs' copies.
        if ids.count > 1, k.standbyId == nil, let first = k.successors().first(where: { g in ids.contains(g.deviceId) && k.device(g.deviceId)?.capabilities.contains(StandbyFeed.capability) == true }) { try k.setStandby(first.deviceId) }
    }

    private static func voters(_ host: ClusterHost, _ k: ClusterKernel, _ rest: [String], now: Int64, _ requireOwner: () throws -> (DeviceRecord, DeviceKeyPair)) throws -> Int32 {
        guard let verb = rest.first, !verb.hasPrefix("--") else {
            let wanted = k.wantedVoters, status = host.voting.status
            if wanted.isEmpty, k.voterPlan == nil { print("One device keeps the cluster's records. \(k.standbyId.flatMap(k.device).map { "\($0.name) has a copy, and you promote it yourself." } ?? "If it is lost, the cluster waits for it.")"); return 0 }
            print("Records: \(status?.line ?? "Cantrip isn't running here, so nobody knows how the voters are")")
            if let pref = k.preferredCoordinator {
                print("Preferred primary: \(k.device(pref)?.name ?? pref) (automatic failback when healthy and caught up)")
            } else {
                print("Preferred primary: off")
            }
            for id in Array(Set(wanted + (k.voterPlan?.nodes.map(\.id) ?? []))).sorted() {
                let d = k.device(id), ready = status?.ready.contains(id) == true
                let role = d?.tier == .witness ? "witness" : id == k.coordinatorId ? "main device" : id == k.preferredCoordinator ? "preferred" : "can take over"
                print("  \(pad(d?.name ?? id, 20))\(pad(role, 16))\(ready ? "voting" : wanted.contains(id) ? "not heard" : "leaving")")
            }
            return 0
        }
        if verb == "preferred" {
            let arg = rest.dropFirst().first(where: { !$0.hasPrefix("--") })
            guard let arg else {
                if let pref = k.preferredCoordinator {
                    print("Preferred primary: \(k.device(pref)?.name ?? pref) (\(pref))")
                } else {
                    print("Preferred primary: off (automatic failback disabled)")
                }
                return 0
            }
            do {
                if arg == "off" || arg == "none" {
                    _ = try requireOwner()
                    try k.setPreferredCoordinator(nil)
                    print("Automatic failback to a preferred primary is off.")
                } else {
                    guard let d = k.device(arg) else { throw CantripCLI.Failure(message: "No such device: \(arg).") }
                    _ = try requireOwner()
                    try k.setPreferredCoordinator(d.id)
                    print("Preferred primary: \(d.name). Leadership returns there automatically once healthy and caught up.")
                }
            } catch let e as ClusterError { throw CantripCLI.Failure(message: e.message) }
            return 0
        }
        do {
            let ids = try wantedVoters(k, rest)
            for d in ids.compactMap(k.device) { if let problem = k.voterProblem(d) { throw CantripCLI.Failure(message: problem) } }
            let (me, key) = try requireOwner()
            try setVoters(k, ids, me: me.id) { ClusterCrypto.sign($0, secretKey: key.secretKey) }
            print(ids.isEmpty ? "\(me.name) alone keeps the cluster's records from now on.\(k.standbyId.flatMap(k.device).map { " \($0.name) stays the standby, which you promote yourself." } ?? "")"
                : "\(ids.count) voters: \(ids.map { k.device($0)?.name ?? $0 }.joined(separator: ", ")). Follow it with `cantrip cluster voters`; Cantrip has to be running here.")
        } catch let e as ClusterError { throw CantripCLI.Failure(message: e.message) }
        return 0
    }

    /// Run on the standby itself (offline failover, or graceful handover with voters), or on the
    /// coordinator with a target device (`cantrip cluster promote <device>`) when voters are active.
    static func promote(_ host: ClusterHost, to target: String?) throws -> Int32 {
        if host.voting.votes {
            if let m = ClusterMember.shared.membership {
                let desired = target ?? m.deviceId
                if let refusal = ownerConsoleRefusal(environment: ProcessInfo.processInfo.environment, stdinIsTTY: isatty(0) == 1, stdoutIsTTY: isatty(1) == 1) {
                    throw CantripCLI.Failure(message: refusal.replacingOccurrences(of: " on the coordinator", with: " on this device"), code: 2)
                }
                try authenticateOwner("hand cluster leadership to \(desired)")
                let payload = try JSONSerialization.data(withJSONObject: ["target": desired], options: [.sortedKeys])
                let reply = try wait {
                    try await ClusterMember.shared.request(m.address, "POST", "/cluster/v1/handover", body: payload, signedAs: m.deviceId, timeout: 15)
                }
                guard reply.status == 200 else {
                    throw CantripCLI.Failure(message: reply.json["error"] as? String ?? "The coordinator refused leadership handover (HTTP \(reply.status)).")
                }
                let epoch = (reply.json["epoch"] as? NSNumber)?.intValue ?? ((m.coordinatorEpoch ?? 1) + 1)
                let to = reply.json["to"] as? String ?? desired
                let from = reply.json["from"] as? String ?? m.coordinatorId
                ClusterSettings.announce()
                print("Handed leadership from \(from) to \(to) (epoch \(epoch)). \(to) takes over within a few seconds.")
                return 0
            }
            guard host.hasCluster, let k = host.openKernel(), let me = k.coordinatorId else {
                throw CantripCLI.Failure(message: "This device isn't in a cluster.")
            }
            guard let desired = target, !desired.isEmpty else {
                throw CantripCLI.Failure(message: "This device already coordinates its cluster. Name another voting host to hand over to: `cantrip cluster promote <device>`.")
            }
            guard desired != me else { throw CantripCLI.Failure(message: "This device already coordinates its cluster.") }
            if let refusal = ownerConsoleRefusal(environment: ProcessInfo.processInfo.environment, stdinIsTTY: isatty(0) == 1, stdoutIsTTY: isatty(1) == 1) {
                throw CantripCLI.Failure(message: refusal, code: 2)
            }
            guard let d = k.device(desired), d.state == .ready else { throw CantripCLI.Failure(message: "\(desired) isn't ready to coordinate right now.") }
            guard k.voterPlan?.nodes.contains(where: { $0.id == desired }) == true, k.successors().contains(where: { $0.deviceId == desired }) else {
                throw CantripCLI.Failure(message: "\(d.name) isn't an eligible voting coordinator.")
            }
            if let status = host.voting.status, !status.ready.contains(desired) {
                throw CantripCLI.Failure(message: "\(d.name)'s voter store isn't ready yet.")
            }
            if k.homeCopy, let homeStatus = try? PrivateFile.read(HomeCopyFeed.Status.self, from: host.folder.appendingPathComponent("home-copy-status.json")) {
                let receiver = homeStatus.receivers.first { $0.id == desired }
                guard homeStatus.whole, let receiver, receiver.log == homeStatus.log, receiver.n >= homeStatus.head else {
                    throw CantripCLI.Failure(message: "Home's copy on \(d.name) isn't caught up yet. Try again in a moment.")
                }
            }
            try authenticateOwner("hand cluster leadership to \(d.name)")
            let localAddress = "http://127.0.0.1:\(AppSettings.shared.remoteControlPort)"
            let payload = try JSONSerialization.data(withJSONObject: ["target": desired], options: [.sortedKeys])
            do {
                let reply = try wait {
                    try await ClusterMember.shared.request(localAddress, "POST", "/cluster/v1/handover", body: payload, signedAs: me, timeout: 15)
                }
                guard reply.status == 200 else {
                    throw CantripCLI.Failure(message: reply.json["error"] as? String ?? "The coordinator refused leadership handover (HTTP \(reply.status)).")
                }
                let epoch = (reply.json["epoch"] as? NSNumber)?.intValue ?? (k.coordinatorEpoch + 1)
                ClusterSettings.announce()
                print("Handed leadership from \(me) to \(d.name) (epoch \(epoch)). \(d.name) takes over within a few seconds.")
                return 0
            } catch let failure as CantripCLI.Failure {
                throw failure
            } catch {
                // Local HTTP server isn't listening (e.g. direct store test); fall back to the running voter store.
                do {
                    try k.settleStore()
                    let epoch = k.coordinatorEpoch
                    guard try host.voting.store.store.transfer(epoch: epoch, from: me, to: desired) else { throw KernelStore.deposed }
                    _ = try? host.voting.store.handOver(to: desired)
                    ClusterSettings.announce()
                    print("Handed leadership from \(me) to \(d.name) (epoch \(epoch + 1)). \(d.name) takes over within a few seconds.")
                    return 0
                } catch let e as ClusterError {
                    throw CantripCLI.Failure(message: e.message)
                }
            }
        }
        guard let m = ClusterMember.shared.membership else { throw CantripCLI.Failure(message: host.hasCluster ? "This device already coordinates its cluster." : "This device isn't in a cluster.") }
        guard target == nil || target == m.deviceId else { throw CantripCLI.Failure(message: "Run this on \(target!) itself: only the standby can take over.") }
        guard let position = ClusterMember.shared.copy.position else { throw CantripCLI.Failure(message: "This device keeps no copy of the cluster, so it can't take over.") }
        if let refusal = ownerConsoleRefusal(environment: ProcessInfo.processInfo.environment, stdinIsTTY: isatty(0) == 1, stdoutIsTTY: isatty(1) == 1) {
            throw CantripCLI.Failure(message: refusal.replacingOccurrences(of: " on the coordinator", with: " on this device"), code: 2)
        }
        print("""
        This device takes over from \(m.coordinatorName), with everything up to change \(position.seq).
        First make sure that \(m.coordinatorName) is off or can't be reached. If it still runs somewhere, what it changes from now on won't count: \
        it keeps that as a snapshot for you when it is back.
        Type "take over" to go on:
        """, terminator: " ")
        guard readLine()?.trimmingCharacters(in: .whitespaces).lowercased() == "take over" else { throw CantripCLI.Failure(message: "Nothing changed.", code: 1) }
        try authenticateOwner("make this Mac coordinate your Cantrip cluster")
        do {
            var p = try ClusterMember.shared.copy.promotion(signerId: m.deviceId, knows: (m.epoch, []), now: nowMs())
            p.signature = try host.sign(try ClusterText.promotion(p))
            try ClusterMember.shared.copy.promote(p, now: nowMs())
        } catch let e as ClusterError { throw CantripCLI.Failure(message: e.message) }
        ClusterSettings.announce()
        print("This device coordinates \(m.clusterName) now. Its other devices follow within a minute, and \(m.coordinatorName) joins again as the standby when it is back.")
        return 0
    }

    static func snapshot(_ host: ClusterHost, _ words: [String]) throws -> Int32 {
        let all = SplitSnapshot.all(host, now: nowMs())
        func day(_ ms: Int64) -> String { Date(timeIntervalSince1970: Double(ms) / 1000).formatted(date: .abbreviated, time: .shortened) }
        do {
            switch words.first {
            case nil:
                if all.isEmpty { print("No snapshots: this device changed nothing alone.") }
                for s in all { print("\(s.id)  \(day(s.at)), when \(s.holderName) had taken over. Goes on \(day(s.at + SplitSnapshot.keepMs)).") }
            case "show":
                guard let s = all.first(where: { $0.id == words.dropFirst().first }) else { throw CantripCLI.Failure(message: "No such snapshot.") }
                let items = SplitSnapshot.items(try SplitSnapshot.open(s, host))
                print(items.isEmpty ? "Nothing that matters changed here alone." : "Changed here alone. None of it was applied anywhere; do again on \(s.holderName) what you still want.")
                for i in items { print("  \(pad(i.kind, 16))\(i.what)") }
            case "forget":
                try SplitSnapshot.forget(words.dropFirst().first ?? "", host)
                print("Forgotten.")
            default: throw CantripCLI.Failure(message: "Use snapshot, snapshot show <id> or snapshot forget <id>.")
            }
        } catch let e as ClusterError { throw CantripCLI.Failure(message: e.message) }
        return 0
    }

    private static func upgrade(_ k: ClusterKernel, _ verb: String?, only: String?, json: Bool, now: Int64, _ requireOwner: () throws -> (DeviceRecord, DeviceKeyPair)) throws -> Int32 {
        switch verb {
        case nil where !json:
            guard let item = MainActor.assumeIsolated({ UpgradeKeeper.shared.item() }) else { throw CantripCLI.Failure(message: "Every device already has this Mac's build.") }
            print("\(item.label): \(only.map { k.device($0)?.name ?? $0 } ?? "all devices"), one at a time.")
            let (me, key) = try requireOwner()
            let text = try ClusterText.setting(key: item.key, value: item.value, revision: item.revision, signerId: me.id)
            _ = try UpgradeKeeper.start(k, item, signer: me.id, signature: ClusterCrypto.sign(text, secretKey: key.secretKey), only: only, now: now)
            print("Started. Follow it with `cantrip cluster upgrade status`; Cantrip has to be running here.")
        case nil, "status":
            let u = k.upgrade()
            if json {
                print(u.map { String(decoding: (try? JSONEncoder().encode($0)) ?? Data("null".utf8), as: UTF8.self) } ?? "null")
            } else {
                let view = DevicesView(k, local: true, now: now, share: [], upgrade: .init(rollout: u))
                let fields = ClusterDevicesPage.sections(view).first { $0["id"] as? String == "upgrade" }?["fields"] as? [[String: Any]] ?? []
                for f in fields where f["type"] as? String == "info" { print(pad(f["label"] as? String ?? "", 20) + (f["value"] as? String ?? "")) }
                if u == nil { print("No upgrade has run.") }
            }
        case "pause", "abort": print(try UpgradeKeeper.change(k, verb!, now: now))
        case "resume":
            // A device that failed is tried again, and that is the owner's to say.
            _ = try requireOwner()
            print(try UpgradeKeeper.change(k, "resume", now: now))
        default: throw CantripCLI.Failure(message: "Use upgrade [--device D], or upgrade status, pause, resume or abort.")
        }
        return 0
    }

    static func draftServices(_ file: URL) throws -> [String: ServiceDefinition] {
        guard let data = try? Data(contentsOf: file) else { return [:] }
        do { return try JSONDecoder().decode([String: ServiceDefinition].self, from: data) } catch {
            throw CantripCLI.Failure(message: "\(file.path) can't be read as services. Fix or remove it first.")
        }
    }

    /// `add` or `remove` applied to the draft.
    static func editServices(_ draft: [String: ServiceDefinition], _ verb: String, _ args: [String]) throws -> [String: ServiceDefinition] {
        var all = draft
        guard let name = args.first, !name.hasPrefix("-") else { throw CantripCLI.Failure(message: "Name the service.") }
        switch verb {
        case "remove":
            guard all.removeValue(forKey: name) != nil else { throw CantripCLI.Failure(message: "The draft has no service \(name).") }
        case "add":
            let at = args.firstIndex(of: "--") ?? args.endIndex, options = Array(args[..<at]), program = Array(args[at...].dropFirst())
            guard let port = flag(options, "--port").flatMap(Int.init) else { throw CantripCLI.Failure(message: "Give the port clients use: --port 8796") }
            var data = ServiceData(kind: .none)
            if let text = flag(options, "--data"), text != "none" {
                let parts = text.split(separator: ":", maxSplits: 1).map(String.init)
                guard parts.count == 2, let kind = ServiceData.Kind(rawValue: parts[0]) else { throw CantripCLI.Failure(message: "--data is none, folder:DIR, shared:DIR,DIR or device:ID.") }
                data = ServiceData(kind: kind, path: kind == .folder ? parts[1] : nil, paths: kind == .shared ? parts[1].split(separator: ",").map(String.init) : nil, device: kind == .device ? parts[1] : nil)
            }
            var env: [String: String] = [:]
            for (i, option) in options.enumerated() where option == "--env" && i + 1 < options.count {
                let pair = options[i + 1].split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false).map(String.init)
                guard pair.count == 2 else { throw CantripCLI.Failure(message: "--env takes NAME=VALUE.") }
                env[pair[0]] = pair[1]
            }
            if let ram = flag(options, "--ram"), Double(ram) == nil { throw CantripCLI.Failure(message: "--ram takes a number of GB.") }
            all[name] = ServiceDefinition(title: flag(options, "--title") ?? name, port: port, command: program.first, args: Array(program.dropFirst()), cwd: flag(options, "--cwd"), env: env,
                                          requires: (flag(options, "--requires") ?? "").split(separator: ",").map(String.init), minFreeRamGB: flag(options, "--ram").flatMap(Double.init),
                                          health: flag(options, "--health") ?? "/", data: data)
        default: throw CantripCLI.Failure(message: "Use service, service add or service remove.")
        }
        if let problem = ClusterServices.problem(all) { throw CantripCLI.Failure(message: problem) }
        return all
    }

    /// Runs `body` to its end from the synchronous CLI.
    private static func wait<T: Sendable>(_ body: @escaping @Sendable () async throws -> T) throws -> T {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result: Result<T, Error>!
        Task.detached {
            do { result = .success(try await body()) } catch { result = .failure(error) }
            done.signal()
        }
        done.wait()
        do { return try result.get() } catch let e as ClusterError { throw CantripCLI.Failure(message: e.message) }
    }

    /// Joining lets another device change this Mac's settings, so an agent can't ask for it.
    static func join(_ address: String?, name: String?) throws -> Int32 {
        guard let address else { throw CantripCLI.Failure(message: "Give the other device's address: `cantrip cluster join https://desk-a.example.ts.net`.") }
        if let refusal = ownerConsoleRefusal(environment: ProcessInfo.processInfo.environment, stdinIsTTY: isatty(0) == 1, stdoutIsTTY: isatty(1) == 1) {
            throw CantripCLI.Failure(message: refusal.replacingOccurrences(of: " on the coordinator", with: " on this Mac"), code: 2)
        }
        let member = ClusterMember.shared
        let own = name ?? Host.current().localizedName ?? "Mac"
        let code = try wait { try await member.requestJoin(address, name: own) }
        if let code { print("Code: \(code)") }
        print("Asked to join. Approve \(own) in Cantrip's Settings › Devices on the other device or a paired phone. Waiting up to 5 minutes…")
        let state = try wait { () -> String in
            while true {
                let state = (try? await member.pollJoin()) ?? "pending"
                if state != "pending" { return state }
                try await Task.sleep(for: .seconds(2)) // check:allow-timer: bounded by the request's 5-minute expiry, in the CLI process only
            }
        }
        guard state == "admitted", let m = member.membership else {
            print(state == "refused" ? "The owner refused the request." : "The request expired. Run the command again.")
            return 1
        }
        ClusterSettings.announce()
        print("Joined \(m.clusterName) as \(m.roles.joined(separator: " ")). Shared settings now come from \(m.coordinatorName).")
        return 0
    }

    static func leave() throws -> Int32 {
        guard let m = ClusterMember.shared.membership else { throw CantripCLI.Failure(message: "This Mac isn't a member of another device's cluster.") }
        if let refusal = ownerConsoleRefusal(environment: ProcessInfo.processInfo.environment, stdinIsTTY: isatty(0) == 1, stdoutIsTTY: isatty(1) == 1) {
            throw CantripCLI.Failure(message: refusal.replacingOccurrences(of: " on the coordinator", with: " on this Mac"), code: 2)
        }
        ClusterMember.shared.erase()
        ClusterSettings.announce()
        print("Left \(m.clusterName) and erased this Mac's cluster key. Remove it on \(m.coordinatorName) too, under Settings › Devices.")
        return 0
    }

    /// The local password or Touch ID prompt the design requires for console approvals.
    static func authenticateOwner(_ reason: String) throws {
        let context = LAContext()
        var error: NSError?
        guard context.canEvaluatePolicy(.deviceOwnerAuthentication, error: &error) else {
            throw CantripCLI.Failure(message: "Refused: this Mac can't ask for your password or Touch ID (\(error?.localizedDescription ?? "unavailable")).", code: 2)
        }
        let done = DispatchSemaphore(value: 0)
        var ok = false
        context.evaluatePolicy(.deviceOwnerAuthentication, localizedReason: reason) { success, _ in
            ok = success
            done.signal()
        }
        done.wait()
        if !ok { throw CantripCLI.Failure(message: "Refused: not confirmed.", code: 2) }
    }

    static func statusJSON(_ k: ClusterKernel, now: Int64) -> [String: Any] {
        [
            "cluster": true, "clusterId": k.clusterId ?? "", "name": k.clusterName, "epoch": k.epoch, "coordinator": k.coordinatorId ?? "",
            "protocol": ClusterProtocol.version,
            "devices": k.devices().map { d -> [String: Any] in
                ["id": d.id, "name": d.name, "tier": d.tier.rawValue, "roles": d.roles.map(\.rawValue), "protocol": d.proto,
                 "capabilities": d.capabilities, "backends": d.signins.filter { $0.value == .verified }.keys.sorted(),
                 "probe": (try? JSONSerialization.jsonObject(with: Data(d.probeJSON.utf8))) ?? [:]]
                    .merging(ClusterReporting.fields(d, coordinator: k.coordinatorId, now: now)) { $1 }
            },
            "holds": k.holds(now: now).map { ["scope": $0.scope, "reason": $0.reason, "source": $0.source] },
            "leases": k.leases(now: now).map { ["resource": $0.resource, "holder": $0.holder, "device": $0.deviceId, "generation": $0.generation] },
            "secrets": k.secretList().map { ["name": $0.name, "version": $0.version, "recipients": $0.recipients, "pending": $0.pending] },
            "joinRequests": k.pendingRequests(now: now).map { ["id": $0.id, "device": $0.deviceId, "name": $0.name, "tier": $0.tier.rawValue,
                                                               "roles": $0.requestedRoles.map(\.rawValue), "viaTailnet": !$0.tailnetNode.isEmpty] },
            "recoveryKey": k.hasRecoveryKey,
            "kernel": k.isReplicated ? ["voters": k.voters().sorted(), "ready": ClusterHost.shared.voting.status?.ready ?? [], "state": ClusterHost.shared.voting.status.map { $0.isWhole ? "ok" : $0.leads ? "degraded" : "no-majority" } ?? "unknown"] as [String: Any]
                : ["voters": [k.coordinatorId ?? ""], "ready": [k.coordinatorId ?? ""], "state": "ok"],
        ]
    }

    static func pad(_ s: String, _ n: Int) -> String { s.count >= n ? s + " " : s + String(repeating: " ", count: n - s.count) }

    static func renderStatus(_ k: ClusterKernel, now: Int64, zone: TimeZone = .current) -> String {
        var lines: [String] = []
        let devices = k.devices()
        let coordinator = devices.first { $0.id == k.coordinatorId }?.name ?? k.coordinatorId ?? "none"
        lines.append("Cluster \(k.clusterName) · \(devices.count) device\(devices.count == 1 ? "" : "s") · coordinator \(coordinator) (epoch \(k.epoch)) · protocol \(ClusterProtocol.version)")
        if k.isReplicated || k.voterPlan != nil { lines.append("Kernel \(ClusterHost.shared.voting.status?.line ?? "state unknown: Cantrip isn't running here")") }
        if let s = k.standbyId.flatMap(k.device) { lines.append("Standby \(s.name) · \(k.standbyHeard.map { "asked \(ago($0.at, now))" } ?? "no copy yet")") }
        lines.append("")
        let many = devices.count > 1
        lines.append(pad("DEVICE", 16) + pad("ROLES", 44) + pad("STATE", many ? 15 : 10) + (many ? pad("PROTO", 7) + "LAST REPORT" : "PROTO"))
        for d in devices {
            let roles = d.roles.map(\.rawValue).joined(separator: " ") + (d.tier == .linuxMember ? " (linux member)" : d.tier == .witness ? " (witness)" : "")
            let state = ClusterReporting.state(d, coordinator: k.coordinatorId, now: now).replacingOccurrences(of: "-", with: " ")
            lines.append(pad(d.name, 16) + pad(roles, 44) + pad(state, many ? 15 : 10)
                + (many ? pad(String(d.proto), 7) + ClusterReporting.lastReport(d, coordinator: k.coordinatorId, now: now, zone: zone) : String(d.proto)))
        }
        lines.append("")
        lines.append("CAPABILITIES")
        for d in devices { lines.append(pad(d.name, 16) + (d.capabilities.isEmpty ? "—" : d.capabilities.joined(separator: " "))) }
        lines.append("")
        lines.append("BACKENDS (signed in)")
        for d in devices {
            let verified = d.signins.filter { $0.value == .verified }.keys.sorted()
            lines.append(pad(d.name, 16) + (d.tier == .witness ? "none (a witness only votes)" : d.tier == .linuxMember ? "none (Linux members take no AI sessions)" : verified.isEmpty ? "none · sign in on this device to take sessions" : verified.joined(separator: " ")))
        }
        let requests = k.pendingRequests(now: now)
        if !requests.isEmpty {
            lines.append("")
            lines.append("JOIN REQUESTS")
            for r in requests { lines.append(pad(String(r.id.prefix(8)), 16) + "\(r.name) (\(r.tier.rawValue)) asks for \(r.requestedRoles.map(\.rawValue).joined(separator: " "))") }
        }
        let secrets = k.secretList()
        if !secrets.isEmpty {
            lines.append("")
            lines.append("SECRETS (names and scopes only)")
            for s in secrets { lines.append(pad(s.name, 16) + "v\(s.version) · \(s.recipients.count) device(s)") }
        }
        let holds = k.holds(now: now)
        if !holds.isEmpty {
            lines.append("")
            lines.append("HOLDS")
            for h in holds { lines.append("deploy hold (\(h.scope)) · \(h.reason) · from \(h.source)") }
        }
        return lines.joined(separator: "\n")
    }
    #endif
}
