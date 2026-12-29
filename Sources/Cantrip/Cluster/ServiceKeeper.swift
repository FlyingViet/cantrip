import Foundation
#if canImport(CantripCluster)
import CantripCluster

/// The coordinator's side of services that follow health (design section 16, phase 4): gives each
/// one a device that has what it needs, moves it when that device drains or is gone, and keeps its
/// address answering. The kernel's compare-and-set decides who runs it; a service starts on a new
/// device only after the old one stopped it, or must have (`ClusterServices.failMs`).
@MainActor
final class ServiceKeeper {
    static let shared = ServiceKeeper()

    let gateway = ServiceGateway()
    private var host: ClusterHost { ClusterSettings.host }
    private var relay: ClusterRelay { .shared }
    private var runner: ServiceRunner { .shared }
    private var timer: DispatchSourceTimer?
    private var busy: Set<String> = []
    /// Devices a service just failed on, and until when they are left out.
    private var failed: [String: [String: UInt64]] = [:]
    private var probed: UInt64 = 0
    private var probing = false
    /// The services this device last checked itself for. A new one waits for that, or it would look impossible here.
    private var listed: [String: ServiceDefinition] = [:]
    /// A protected process on this device, looked for every ten seconds.
    private var checked: UInt64 = 0
    private(set) var benchmark: String?
    private var triedCopy: [String: UInt64] = [:]
    private var ports: [String: Int] = [:]
    /// Ports in use by another program.
    private(set) var portProblems: [String: String] = [:]
    private var announced: [String] = []
    var copyEveryMs: UInt64 = 300_000
    /// How long before a drain's deadline a service nobody can take is stopped and its data collected.
    var lastCallMs: Int64 = 45_000

    // Read by the gateway and the member routes on their own threads.
    nonisolated private let lock = NSLock()
    nonisolated(unsafe) private var routes: [String: ServiceGateway.Route] = [:]
    nonisolated(unsafe) private var reasons: [String: String] = [:]
    nonisolated(unsafe) private var seen: [String: UInt64] = [:]
    nonisolated(unsafe) private var reports: [String: [String: ServiceRunner.Report]] = [:]

    // MARK: Start

    /// With every change of the cluster or of the settings that make a service.
    func refresh() {
        if ClusterSettings.membership != nil {
            stop()
            runner.registry = { [member = ClusterSettings.member] in member.serviceRegistry() }
            runner.fenced = { true }
            runner.folder = { [host] in host.folder }
            return
        }
        guard host.hasCluster, !definitions().isEmpty else { return stop() }
        if timer == nil {
            runner.stopAllSoon()
            runner.registry = { [weak host] in host?.withKernel { $0.serviceRegistry().mapValues { $0.localized() } } ?? [:] }
            runner.fenced = { false }
            runner.folder = { [host] in host.folder }
            gateway.route = { [weak self] name in self?.lock.withLock { self?.routes[name] } ?? nil }
            gateway.why = { [weak self] name in self?.lock.withLock { self?.reasons[name] } ?? "This service is moving to another device. Try again in a moment." }
            gateway.apiKey = { AppSettings.shared.openAIEndpointKey }
            gateway.onListen = { name, port, error in Task { @MainActor in ServiceKeeper.shared.listening(name, port, error) } }
            // A device counts as just seen when Cantrip starts: it gets its full time to report.
            let now = ServiceRunner.clock()
            lock.withLock { for id in host.withKernel({ $0.devices().map(\.id) }) ?? [] { seen[id] = now } }
            let t = DispatchSource.makeTimerSource(queue: .main)
            t.schedule(deadline: .now(), repeating: 1, leeway: .milliseconds(200))
            t.setEventHandler { MainActor.assumeIsolated { ServiceKeeper.shared.tick() } }
            timer = t
            t.resume()
            onManage?()
        }
        tick()
    }

    /// Also when Cantrip quits.
    func stop() {
        guard timer != nil else { return }
        timer?.cancel()
        timer = nil
        ports = [:]
        gateway.listen([:])
        runner.stopAllSoon()
        lock.withLock { (routes, reasons, reports) = ([:], [:], [:]) }
        portProblems = [:]
        onManage?()
    }

    private func listening(_ name: String, _ port: Int?, _ error: String?) {
        portProblems[name] = error
        if name == ClusterServices.modelAPI, timer != nil { AppSettings.shared.reportOpenAIEndpoint(listening: port, error: error) }
    }

    /// `managesModelAPI` may have changed.
    var onManage: (() -> Void)?
    /// Whether Cantrip's own API answers through the cluster, so the ordinary listener stays off.
    var managesModelAPI: Bool { timer != nil && definitions()[ClusterServices.modelAPI] != nil }

    /// The registry an owner signed, and Cantrip's own API while its settings have it on and another device could run it.
    func definitions() -> [String: ServiceDefinition] {
        var all = host.withKernel { $0.serviceRegistry() } ?? [:]
        let s = AppSettings.shared
        if s.openAIEndpointEnabled, ClusterSettings.isCoordinatorSharing() {
            all[ClusterServices.modelAPI] = ServiceDefinition(title: "OpenAI-compatible API", port: s.openAIEndpointPort, health: "/v1/models")
        }
        return all
    }

    // MARK: What members say

    /// With each heartbeat, on the route's own thread. Its answer lists what the device should run.
    nonisolated func heard(_ device: String, _ said: [String: Any]?, _ k: ClusterKernel) -> [String: Int]? {
        let all = (said ?? [:]).compactMapValues { ($0 as? [String: Any]).flatMap(ServiceRunner.Report.init(json:)) }
        lock.withLock { seen[device] = ServiceRunner.clock(); reports[device] = all }
        let wanted = k.services(on: device)
        return wanted.isEmpty && all.isEmpty ? nil : wanted
    }

    private func silence(_ device: String) -> UInt64 {
        let now = ServiceRunner.clock()
        return lock.withLock { now - min(now, seen[device] ?? 0) }
    }

    // MARK: The loop

    func tick() {
        let all = definitions(), now = ClusterSettings.now()
        guard let (me, state) = host.withKernel({ k -> (String, [String]) in
            try? k.syncServices(Set(all.keys), now: now)
            try? k.tick(now)
            return (k.coordinatorId ?? "", k.devices().map { "\($0.id)|\($0.state.rawValue)" } + k.services().map { "\($0.name)|\($0.deviceId)|\($0.epoch)|\($0.state.rawValue)|\($0.copiedAt)" })
        }) else { return stop() }
        // A finished drain or a new copy: an open Settings page reloads.
        let shown = state + portProblems.map { "\($0.key)|\($0.value)" }.sorted()
        if shown != announced {
            announced = shown
            host.onChange?()
        }
        let want = all.mapValues(\.port)
        if want != ports { ports = want; gateway.listen(want) }
        if all.isEmpty { return stop() }
        // Its own capabilities follow the list and what is installed and mounted.
        if !probing, all != listed || ServiceRunner.clock() - probed > 120_000 {
            (probing, probed) = (true, ServiceRunner.clock())
            Task {
                await ClusterSettings.probeSelf()
                (probing, listed) = (false, all)
            }
        }
        let own = host.withKernel { $0.services(on: me) } ?? [:]
        let asked = ServiceRunner.clock(), runner = runner
        var names: [String] = []
        if asked - checked > 10_000 { checked = asked; names = relay.protected() }
        let find = ClusterRunner.shared.runningProcess, look = !names.isEmpty
        Task.detached { // Stopping waits for the program to end.
            runner.apply(own, asked: asked)
            let mine = runner.reports, benchmark = look ? find(names) : nil
            await MainActor.run {
                if look { ServiceKeeper.shared.benchmark = benchmark }
                ServiceKeeper.shared.settle(all, me: me, mine: mine)
            }
        }
    }

    private func settle(_ all: [String: ServiceDefinition], me: String, mine: [String: ServiceRunner.Report]) {
        guard timer != nil else { return }
        lock.withLock { reports[me] = mine; seen[me] = ServiceRunner.clock() }
        let rows = host.withKernel { $0.services() } ?? []
        publish(rows, me: me)
        for p in rows where !busy.contains(p.name) {
            guard let d = all[p.name] else { continue }
            let work = Task { @MainActor in
                defer { busy.remove(p.name) }
                do { try await look(p, d, me: me) } catch {
                    Log.write("cluster-service: \(p.name): \((error as? ClusterError)?.message ?? error.localizedDescription)")
                }
                publish(host.withKernel { $0.services() } ?? [], me: me)
            }
            _ = work
            busy.insert(p.name)
        }
    }

    /// Services about to stop: their addresses take no new request.
    private var closing: Set<String> = []

    private func publish(_ rows: [ServicePlacement], me: String) {
        lock.withLock {
            (routes, reasons) = ([:], [:])
            for p in rows {
                if !closing.contains(p.name), p.state == .running || p.state == .starting, let r = reports[p.deviceId]?[p.name], r.epoch == p.epoch, r.healthy {
                    routes[p.name] = p.deviceId == me ? r.port.map { .here(port: $0) } : .there(device: p.deviceId, epoch: p.epoch)
                }
                if p.state == .noHost || p.state == .off { reasons[p.name] = p.state == .off ? "This service is stopped. Start it in Cantrip's Settings › Devices." : p.detail + "." }
            }
        }
    }

    private func set(_ p: ServicePlacement, _ state: ServicePlacement.State, _ detail: String = "") {
        guard p.state != state || p.detail != detail else { return }
        _ = host.withKernel { try? $0.setServiceState(p.name, epoch: p.epoch, state, detail: detail, now: ClusterSettings.now()) }
        ClusterSettings.host.onChange?()
    }

    private func look(_ p: ServicePlacement, _ d: ServiceDefinition, me: String) async throws {
        if p.state == .off { return }
        guard !p.deviceId.isEmpty else {
            guard listed[p.name] == d else { return }
            return try await place(p, d, me: me)
        }
        guard let device = host.withKernel({ $0.device(p.deviceId) }) ?? nil else { return }
        let quiet = silence(p.deviceId)
        if p.deviceId != me, quiet >= UInt64(ClusterServices.failMs) {
            Log.write("cluster-service: \(p.name) lost \(p.deviceId) (\(quiet / 1000) s)")
            return try await move(p, d, me: me, gone: true)
        }
        if p.state == .moving { return try await move(p, d, me: me, gone: false) } // Cantrip quit in the middle.
        if device.state == .draining {
            return try await move(p, d, me: me, gone: false)
        }
        let report = lock.withLock { reports[p.deviceId]?[p.name] }
        guard let report, report.epoch == p.epoch else { return }
        if report.healthy {
            set(p, .running)
            return await copy(p, d, me: me)
        }
        if report.failures >= 3 {
            failed[p.name, default: [:]][p.deviceId] = ServiceRunner.clock() + 300_000
            let choice = choose(p.name, d, me: me, not: [p.deviceId: "couldn't run it"], only: only(p, d))
            if choice.device != nil { return try await move(p, d, me: me, gone: false) }
        }
        set(p, .starting, report.error.isEmpty ? "" : "\(device.name): \(report.error)")
    }

    // MARK: Where

    /// A folder that was never copied exists on one device only.
    private func only(_ p: ServicePlacement, _ d: ServiceDefinition) -> String? {
        guard d.data.kind == .folder, p.copiedAt == 0, !p.holder.isEmpty else { return nil }
        return silence(p.holder) < UInt64(ClusterServices.failMs) ? nil : p.holder
    }

    func choose(_ name: String, _ d: ServiceDefinition, me: String, not: [String: String] = [:], only: String? = nil, prefer: String? = nil) -> ClusterServices.Choice {
        let now = ServiceRunner.clock()
        var left = not
        for (id, until) in failed[name] ?? [:] where until > now && left[id] == nil { left[id] = "couldn't run it" }
        return host.withKernel { k in
            let devices = k.placementView()
            let offline = Set(devices.map(\.id).filter { $0 != me && silence($0) > 10_000 })
            for d in devices where d.id != me && left[d.id] == nil && d.capabilities.contains(TabMoves.capability) && !relay.knowsBusy(d.id) {
                left[d.id] = "hasn't said yet whether it runs a benchmark"
            }
            return ClusterServices.choose(devices, name: name, d, offline: offline, exclusive: TabMoves.shared.exclusive(k, running: benchmark), not: left, only: only, prefer: prefer)
        } ?? .init(device: nil, reasons: [:])
    }

    func names() -> [String: String] { host.withKernel { Dictionary(uniqueKeysWithValues: $0.devices().map { ($0.id, $0.name) }) } ?? [:] }

    private func place(_ p: ServicePlacement, _ d: ServiceDefinition, me: String, to: String? = nil) async throws {
        // Where it always ran, the first time; afterwards where its data is.
        let first = p.copiedAt == 0 && p.state == .waiting
        let choice = choose(p.name, d, me: me, only: to ?? only(p, d), prefer: first ? me : p.holder)
        guard let target = choice.device else { return set(p, .noHost, ClusterServices.noHost(choice, names: names())) }
        try await bring(p, d, to: target, me: me)
        try await begin(p, on: target, me: me)
    }

    private func begin(_ p: ServicePlacement, on target: String, me: String) async throws {
        let epoch = try kernel { try $0.assignService(p.name, epoch: p.epoch, to: target, state: .starting, now: ClusterSettings.now()) }
        Log.write("cluster-service: \(p.name) goes to \(target) (epoch \(epoch))")
        ClusterSettings.host.onChange?()
        // Its next heartbeat says so too; this only saves the wait.
        _ = try? await step(target, "service.start", ["name": p.name, "epoch": epoch], me: me, seconds: 10)
        for _ in 0..<120 {
            let up = target == me ? runner.port(p.name, epoch: epoch) != nil : lock.withLock { reports[target]?[p.name].map { $0.epoch == epoch && $0.healthy } ?? false }
            if up {
                if target == me { lock.withLock { reports[me] = runner.reports } }
                _ = host.withKernel { try? $0.setServiceState(p.name, epoch: epoch, .running, now: ClusterSettings.now()) }
                ClusterSettings.host.onChange?()
                return
            }
            try? await Task.sleep(for: .milliseconds(250)) // check:allow-timer: a service that starts; the loop goes on without it after 30 s
        }
    }

    /// `gone`: its device can't be asked, and has stopped it by now.
    private func move(_ p: ServicePlacement, _ d: ServiceDefinition, me: String, gone: Bool, to: String? = nil) async throws {
        let name = p.name, from = p.deviceId
        let choice = choose(name, d, me: me, not: [from: gone ? "is offline" : "is being emptied"], only: to ?? (gone && d.data.kind == .folder && p.copiedAt == 0 ? from : nil))
        guard let target = choice.device else {
            let why = ClusterServices.noHost(choice, names: names())
            let deadline = host.withKernel { $0.drainDeadline(from) } ?? nil
            if !gone, p.state != .moving, (deadline ?? .max) - ClusterSettings.now() > lastCallMs { return set(p, .running, why) } // It serves for as long as it may.
            if !gone {
                try await halt(p, why, me: me)
                if d.data.kind == .folder { try await collect(p, from: from, final: true, me: me) }
            }
            _ = try kernel { try $0.assignService(name, epoch: p.epoch, to: "", state: .noHost, detail: why, now: ClusterSettings.now()) }
            Log.write("cluster-service: \(name): \(why)")
            return
        }
        if !gone, p.state != .moving, d.data.kind == .folder { // Most of it goes over while the service still answers.
            set(p, .running, "Copying its data to \(names()[target] ?? target)")
            try await transfer(name, from: from, to: target, final: false, me: me)
        }
        if !gone {
            try await halt(p, "To \(names()[target] ?? target)", me: me)
        }
        try await bring(p, d, to: target, me: me)
        try await begin(p, on: target, me: me)
    }

    /// How long a service that moves may take to finish the requests it has.
    static let finishSeconds = 10.0

    /// New requests wait, the ones it has finish, and only then is it moving: from that moment its device's next
    /// heartbeat stops it too.
    private func halt(_ p: ServicePlacement, _ why: String, me: String) async throws {
        closing.insert(p.name)
        defer { closing.remove(p.name) }
        publish(host.withKernel { $0.services() } ?? [], me: me)
        await gateway.finishRequests(p.name, seconds: Self.finishSeconds)
        set(p, .moving, why)
        _ = try await step(p.deviceId, "service.stop", ["name": p.name], me: me, seconds: 20)
    }

    // MARK: Data

    private func kernel<T>(_ body: (ClusterKernel) throws -> T) throws -> T {
        guard let value = try host.withKernel(body) else { throw ClusterError(code: "no-cluster", message: "This device has no cluster.", status: 404) }
        return value
    }

    private func step(_ device: String, _ op: String, _ arguments: [String: Any], me: String, seconds: Double) async throws -> [String: Any] {
        if device == me {
            let runner = runner
            nonisolated(unsafe) let arguments = arguments
            nonisolated(unsafe) let out = try await Task.detached { nonisolated(unsafe) let r = try await runner.perform(op, arguments); return r }.value
            return out
        }
        return try await relay.step(device, op, arguments, seconds: seconds)
    }

    private func copyFolder(_ name: String) -> URL { host.folder.appendingPathComponent("services/\(name)-copy") }

    /// The newest folder there is, on the device that will run it.
    private func bring(_ p: ServicePlacement, _ d: ServiceDefinition, to target: String, me: String) async throws {
        guard d.data.kind == .folder, p.holder != target else { return }
        let there = !p.holder.isEmpty && silence(p.holder) < UInt64(ClusterServices.failMs)
        guard there || p.copiedAt > 0 else { throw ClusterError(code: "no-data", message: "Its data is on a device that isn't here.", status: 409) }
        try await transfer(p.name, from: there ? p.holder : nil, to: target, final: true, me: me)
    }

    /// Nil stands for the coordinator's copy.
    private func transfer(_ name: String, from: String?, to: String?, final: Bool, me: String) async throws {
        let move = UUID().uuidString, copy = copyFolder(name)
        relay.beginTransfer(move, writer: from ?? me, reader: to ?? me)
        defer { relay.endTransfer(move) }
        let have: String
        if let to { have = try await step(to, "service.have", ["name": name], me: me, seconds: 300)["have"] as? String ?? "{}" } else {
            have = try await Task.detached { String(decoding: try JSONEncoder().encode(try ServiceFolder.manifest(copy)), as: UTF8.self) }.value
        }
        let hash: String
        if let from { hash = try await step(from, "service.pack", ["name": name, "move": move, "have": have, "final": final], me: me, seconds: 1800)["hash"] as? String ?? "" } else {
            hash = try await Task.detached {
                let file = ClusterRunner.file(move, "data")
                try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
                try ServiceFolder.pack(copy, have: try JSONDecoder().decode(ServiceFolder.Manifest.self, from: Data(have.utf8)), to: file)
                return try ClusterRunner.hash(file)
            }.value
        }
        if let to { _ = try await step(to, "service.unpack", ["name": name, "move": move, "hash": hash], me: me, seconds: 1800) } else {
            try await Task.detached {
                let file = ClusterRunner.file(move, "data")
                guard try ClusterRunner.hash(file) == hash else { throw ClusterError(code: "damaged", message: "The data didn't arrive whole. Nothing was changed.", status: 409) }
                try ServiceFolder.unpack(file, into: copy, replace: true)
            }.value
        }
    }

    private func collect(_ p: ServicePlacement, from: String, final: Bool, me: String) async throws {
        let began = ClusterSettings.now()
        try await transfer(p.name, from: from, to: nil, final: final, me: me)
        _ = try kernel { try $0.recordServiceCopy(p.name, epoch: p.epoch, final: final, now: began) }
    }

    /// A member that is gone took its folder along, so the coordinator keeps a recent copy.
    private func copy(_ p: ServicePlacement, _ d: ServiceDefinition, me: String) async {
        let now = ServiceRunner.clock()
        guard d.data.kind == .folder, p.deviceId != me, triedCopy[p.name].map({ now - $0 >= copyEveryMs }) ?? true else { return }
        triedCopy[p.name] = now
        do { try await collect(p, from: p.deviceId, final: false, me: me) } catch {
            Log.write("cluster-service: couldn't copy \(p.name)'s data: \((error as? ClusterError)?.message ?? error.localizedDescription)")
        }
    }

    // MARK: What a person asks for

    func perform(_ verb: String, _ name: String, to target: String = "") throws -> String {
        guard let d = definitions()[name], let p = host.withKernel({ $0.service(name) }) ?? nil, let me = host.withKernel({ $0.coordinatorId }) ?? nil else {
            throw ClusterError(code: "no-service", message: "That service no longer exists.", status: 404)
        }
        guard !busy.contains(name) else { throw ClusterError(code: "busy", message: "\(d.title) is changing right now. Try again in a moment.", status: 409) }
        func run(_ body: @escaping @MainActor () async throws -> Void) {
            busy.insert(name)
            Task { @MainActor in
                defer { busy.remove(name) }
                do { try await body() } catch { Log.write("cluster-service: \(name): \((error as? ClusterError)?.message ?? error.localizedDescription)") }
                publish(host.withKernel { $0.services() } ?? [], me: me)
            }
        }
        switch verb {
        case "serviceMove":
            failed[name]?[target] = nil
            let choice = choose(name, d, me: me, only: target)
            guard choice.device == target, p.deviceId != target else {
                throw ClusterError(code: "no-host", message: "\(names()[target] ?? target) \(p.deviceId == target ? "already runs it" : choice.reasons[target] ?? "can't run it").", status: 409)
            }
            if p.deviceId.isEmpty { run { try await self.place(p, d, me: me, to: target) } } else {
                guard p.deviceId == me || silence(p.deviceId) < 10_000 else { throw ClusterError(code: "offline", message: "\(names()[p.deviceId] ?? p.deviceId) isn't connected. The service moves by itself if it stays away.", status: 409) }
                run { try await self.move(p, d, me: me, gone: false, to: target) }
            }
            return "\(d.title) is moving to \(names()[target] ?? target)."
        case "serviceRestart":
            guard !p.deviceId.isEmpty else { throw ClusterError(code: "no-host", message: "No device runs it now.", status: 409) }
            run { _ = try await self.step(p.deviceId, "service.restart", ["name": name, "epoch": p.epoch], me: me, seconds: 20) }
            return "Restarting \(d.title)."
        case "serviceStop":
            _ = try kernel { try $0.setServiceState(name, epoch: p.epoch, .off, now: ClusterSettings.now()) }
            return "\(d.title) is stopped. It stays stopped until you start it."
        case "serviceStart":
            guard p.state == .off else { return "\(d.title) is already on." }
            _ = try kernel { try $0.assignService(name, epoch: p.epoch, to: "", state: .waiting, now: ClusterSettings.now()) }
            return "Starting \(d.title)."
        default: throw ClusterError(code: "bad-request", message: "There's no action \(verb).", status: 422)
        }
    }
}

extension ServiceDefinition {
    /// The first device's home folder turned into this one's.
    static let home = (CantripPaths.xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser).path

    func localized(home: String = ServiceDefinition.home) -> ServiceDefinition {
        func path(_ text: String) -> String {
            if text == "~" || text.hasPrefix("~/") { return home + text.dropFirst() }
            guard let r = text.range(of: "^/Users/[^/]+(?=/|$)", options: .regularExpression), text[r] != "/Users/Shared" else { return text }
            return home + text[r.upperBound...]
        }
        var d = self
        d.command = command.map(path)
        d.args = args.map(path)
        d.cwd = cwd.map(path)
        d.env = env.mapValues(path)
        d.data.path = data.path.map(path)
        d.data.paths = data.paths?.map(path)
        return d
    }
}
#endif
