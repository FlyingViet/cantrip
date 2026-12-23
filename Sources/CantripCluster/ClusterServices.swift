import Foundation

// Services that follow health (design sections 5, 7 and 16, phase 4): what each one needs, where its
// data lives, and which device runs it. Mirrors services.ts; both are checked against
// Tests/Fixtures/cluster/services.json. A row exists only for a service the owner registered.

public struct ServiceData: Codable, Equatable, Sendable {
    public enum Kind: String, Codable, Sendable {
        /// Nothing to keep.
        case none
        /// Folders every host reads, such as a mounted share. A device without them can't run the service.
        case shared
        /// One folder that moves with the service.
        case folder
        /// It never leaves one device, so neither does the service.
        case device
    }
    public var kind: Kind
    public var path: String?
    public var paths: [String]?
    public var device: String?
    public init(kind: Kind, path: String? = nil, paths: [String]? = nil, device: String? = nil) {
        (self.kind, self.path, self.paths, self.device) = (kind, path, paths, device)
    }
}

public struct ServiceDefinition: Codable, Equatable, Sendable {
    public var title: String
    /// Where clients find it, on the coordinator's own loopback address. It never changes with a move.
    public var port: Int
    /// The program, or nil for one that Cantrip has built in.
    public var command: String?
    public var args: [String]
    public var cwd: String?
    /// `{port}` here and in `args` becomes the port the program has to listen on.
    public var env: [String: String]
    public var requires: [String]
    public var minFreeRamGB: Double?
    public var health: String
    public var data: ServiceData

    public init(title: String, port: Int, command: String? = nil, args: [String] = [], cwd: String? = nil, env: [String: String] = [:],
                requires: [String] = [], minFreeRamGB: Double? = nil, health: String = "/", data: ServiceData = .init(kind: .none)) {
        self.title = title
        self.port = port
        self.command = command
        self.args = args
        self.cwd = cwd
        self.env = env
        self.requires = requires
        self.minFreeRamGB = minFreeRamGB
        self.health = health
        self.data = data
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        title = try c.decode(String.self, forKey: .title)
        port = try c.decode(Int.self, forKey: .port)
        command = try c.decodeIfPresent(String.self, forKey: .command)
        args = try c.decodeIfPresent([String].self, forKey: .args) ?? []
        cwd = try c.decodeIfPresent(String.self, forKey: .cwd)
        env = try c.decodeIfPresent([String: String].self, forKey: .env) ?? [:]
        requires = try c.decodeIfPresent([String].self, forKey: .requires) ?? []
        minFreeRamGB = try c.decodeIfPresent(Double.self, forKey: .minFreeRamGB)
        health = try c.decodeIfPresent(String.self, forKey: .health) ?? "/"
        data = try c.decodeIfPresent(ServiceData.self, forKey: .data) ?? .init(kind: .none)
    }

    /// What a device needs to run it. A registered program also has to be there: the device's own
    /// check says so with `service:<name>`.
    public func work(_ name: String) -> WorkUnit {
        WorkUnit(kind: .service, requires: requires + ["service:\(name)"], minFreeRamGB: minFreeRamGB)
    }
}

public struct ServicePlacement: Equatable, Sendable {
    public enum State: String, Sendable { case waiting, starting, running, moving, noHost = "no-host", off }
    public var name: String
    /// Empty while no device has it.
    public var deviceId: String
    public var epoch: Int
    public var state: State
    public var detail: String
    public var since: Int64
    /// The device whose data folder is the newest; empty when that is the coordinator's copy.
    public var holder: String
    /// When its folder was last copied to the coordinator; 0 for never.
    public var copiedAt: Int64
    public init(name: String, deviceId: String, epoch: Int, state: State, detail: String, since: Int64, holder: String, copiedAt: Int64) {
        (self.name, self.deviceId, self.epoch, self.state, self.detail, self.since, self.holder, self.copiedAt) = (name, deviceId, epoch, state, detail, since, holder, copiedAt)
    }
}

public enum ClusterServices {
    /// The signed setting that carries the registry's digest.
    public static let key = "services.registry"
    /// A device that hasn't reached the coordinator this long has stopped its services...
    public static let fenceMs: Int64 = 20_000
    /// ...and after this long another device may start them. The difference is the time a stop takes.
    public static let failMs: Int64 = 30_000

    /// Cantrip's own OpenAI-compatible API. It isn't in the registry: its settings make it a service.
    public static let modelAPI = "model-api"

    public static func isName(_ text: String) -> Bool { text.range(of: "^[a-z0-9][a-z0-9-]{0,31}$", options: .regularExpression) != nil }

    /// Why this registry can't be used, or nil.
    public static func problem(_ all: [String: ServiceDefinition]) -> String? {
        var ports: [Int: String] = [:]
        for (name, d) in all.sorted(by: { $0.key < $1.key }) {
            guard isName(name) else { return "A service name is 1-32 small letters, digits and dashes." }
            guard name != modelAPI else { return "\(name) is Cantrip's own service." }
            guard !d.title.isEmpty, d.title.count <= 60, !d.title.utf8.contains(where: { $0 < 32 }) else { return "\(name) needs a title of at most 60 characters." }
            guard (1024...65535).contains(d.port) else { return "\(name) needs a port from 1024 to 65535." }
            if let other = ports[d.port] { return "\(other) and \(name) have the same port." }
            ports[d.port] = name
            guard let command = d.command, !command.isEmpty else { return "\(name) names no program." }
            guard d.health.hasPrefix("/"), !d.health.contains(where: \.isWhitespace) else { return "\(name)'s health address must be a path." }
            switch d.data.kind {
            case .none: break
            case .shared: if (d.data.paths ?? []).isEmpty { return "\(name) names no shared folder." }
            case .folder: if (d.data.path ?? "").split(separator: "/").count < 2 { return "\(name) needs a data folder of its own." }
            case .device: if (d.data.device ?? "").isEmpty { return "\(name) doesn't say which device keeps its data." }
            }
        }
        return nil
    }

    public static func parse(_ body: String) -> [String: ServiceDefinition]? {
        guard let all = try? JSONDecoder().decode([String: ServiceDefinition].self, from: Data(body.utf8)), problem(all) == nil else { return nil }
        return all
    }

    public struct Choice: Equatable, Sendable {
        public var device: String?
        /// Why each device can't take it.
        public var reasons: [String: String]
        public init(device: String?, reasons: [String: String]) { (self.device, self.reasons) = (device, reasons) }
    }

    /// The device to run it on. `offline` haven't answered lately; `not` are left out for another reason.
    public static func choose(_ devices: [PlacementDevice], name: String, _ d: ServiceDefinition, offline: Set<String> = [], exclusive: Set<String> = [],
                              not: [String: String] = [:], only: String? = nil, prefer: String? = nil) -> Choice {
        let work = d.work(name), bound = d.data.kind == .device ? d.data.device : only
        var reasons: [String: String] = [:]
        for device in devices {
            if let bound, device.id != bound { reasons[device.id] = "doesn't have its data" }
            else if device.tier != .member { reasons[device.id] = "is a Linux member" }
            else if offline.contains(device.id) { reasons[device.id] = "is offline" }
            else if let reason = not[device.id] { reasons[device.id] = reason }
            else if let reason = ClusterPlacement.ineligibility(device, work, exclusive: exclusive) { reasons[device.id] = plain(reason, name) }
        }
        let fit = devices.filter { reasons[$0.id] == nil }
        if let prefer, fit.contains(where: { $0.id == prefer }) { return Choice(device: prefer, reasons: reasons) }
        return Choice(device: ClusterPlacement.place(fit, work, exclusive: exclusive), reasons: reasons)
    }

    static func plain(_ reason: String, _ name: String) -> String {
        if reason == "missing service:\(name)" { return "doesn't have its program or folders" }
        if reason.hasPrefix("missing ") { return "has no \(reason.dropFirst("missing ".count))" }
        if reason.hasPrefix("state ") { return "is \(reason.dropFirst("state ".count))" }
        if reason == "exclusive lease held" { return "is running a benchmark" }
        if reason == "no service role" { return "doesn't host services" }
        return reason == "not enough free memory" ? "has too little free memory" : reason
    }

    /// "No eligible host: desk-b has no xcode; laptop is offline"
    public static func noHost(_ choice: Choice, names: [String: String]) -> String {
        let why = choice.reasons.sorted { $0.key.utf8.lexicographicallyPrecedes($1.key.utf8) }.map { "\(names[$0.key] ?? $0.key) \($0.value)" }
        return "No eligible host" + (why.isEmpty ? "" : ": " + why.joined(separator: "; "))
    }
}

extension ClusterKernel {
    static let serviceTables = """
    CREATE TABLE IF NOT EXISTS services (name TEXT PRIMARY KEY, device_id TEXT NOT NULL, epoch INTEGER NOT NULL, state TEXT NOT NULL,
      detail TEXT NOT NULL, since INTEGER NOT NULL, holder TEXT NOT NULL, copied_at INTEGER NOT NULL);
    """

    public func services() -> [ServicePlacement] {
        ((try? db.rows("SELECT * FROM services ORDER BY name")) ?? []).map {
            ServicePlacement(name: $0["name"]!.string, deviceId: $0["device_id"]!.string, epoch: Int($0["epoch"]!.int),
                             state: .init(rawValue: $0["state"]!.string) ?? .waiting, detail: $0["detail"]!.string,
                             since: $0["since"]!.int, holder: $0["holder"]!.string, copiedAt: $0["copied_at"]!.int)
        }
    }

    public func service(_ name: String) -> ServicePlacement? { services().first { $0.name == name } }

    /// The registry an owner signed, checked again here.
    public func serviceRegistry() -> [String: ServiceDefinition] {
        guard let row = settingRows().first(where: { $0.key == ClusterServices.key }),
              refusedSignedSettings([(row.key, row.value, row.revision, row.signerId, row.signature)]).isEmpty,
              let body = blob(row.value), ClusterCrypto.hashHex(body) == row.value else { return [:] }
        return ClusterServices.parse(body) ?? [:]
    }

    /// One row per registered service. A name that is gone loses its row; its device stops it at the next heartbeat.
    public func syncServices(_ names: Set<String>, now: Int64) throws {
        let known = Set(services().map(\.name))
        for name in names.subtracting(known) {
            // A name used before continues its numbers, so nothing still running under an old one is current.
            let epoch = Int(meta("service_epoch.\(name)") ?? "0") ?? 0
            try db.run("INSERT INTO services (name, device_id, epoch, state, detail, since, holder, copied_at) VALUES (?, '', ?, 'waiting', '', ?, ?, 0)",
                       [.text(name), .int(Int64(epoch)), .int(now), .text(coordinatorId ?? "")])
        }
        for name in known.subtracting(names) {
            if let s = service(name) { try setMeta("service_epoch.\(name)", String(s.epoch + 1)) }
            try db.run("DELETE FROM services WHERE name = ?", [.text(name)])
        }
    }

    /// Gives a service to a device, or to none (`to` empty): only from the epoch the caller saw. The epoch
    /// rises, so whatever the last device still says or runs is refused.
    @discardableResult
    public func assignService(_ name: String, epoch: Int, to: String, state: ServicePlacement.State, detail: String = "", now: Int64) throws -> Int {
        try db.exec("BEGIN IMMEDIATE")
        do {
            if !to.isEmpty {
                let d = try liveDevice(to)
                guard d.tier == .member, d.roles.contains(.service), d.state == .ready else {
                    throw ClusterError(code: "not-placeable", message: "\(d.name) takes no services (\(d.state.rawValue)).", status: 409)
                }
            }
            let changed = try db.run("UPDATE services SET device_id = ?, epoch = epoch + 1, state = ?, detail = ?, since = ?, holder = CASE WHEN ? = '' THEN holder ELSE ? END WHERE name = ? AND epoch = ?",
                                     [.text(to), .text(state.rawValue), .text(detail), .int(now), .text(to), .text(to), .text(name), .int(Int64(epoch))])
            guard changed == 1 else { throw ClusterError(code: "stale-service", message: "This service moved in the meantime.", status: 409) }
            try db.exec("COMMIT")
            return epoch + 1
        } catch {
            try? db.exec("ROLLBACK")
            throw error
        }
    }

    /// False when the service moved since `epoch`.
    @discardableResult
    public func setServiceState(_ name: String, epoch: Int, _ state: ServicePlacement.State, detail: String = "", now: Int64) throws -> Bool {
        try db.run("UPDATE services SET since = CASE WHEN state = ? THEN since ELSE ? END, state = ?, detail = ? WHERE name = ? AND epoch = ?",
                   [.text(state.rawValue), .int(now), .text(state.rawValue), .text(detail), .text(name), .int(Int64(epoch))]) == 1
    }

    /// The coordinator has the folder as it was `now`. `final` when the service has stopped, so nothing newer exists.
    public func recordServiceCopy(_ name: String, epoch: Int, final: Bool, now: Int64) throws {
        try db.run("UPDATE services SET copied_at = ?, holder = CASE WHEN ? = 1 THEN '' ELSE holder END WHERE name = ? AND epoch = ?",
                   [.int(now), .int(final ? 1 : 0), .text(name), .int(Int64(epoch))])
    }

    /// What a device should be running, for its heartbeat. One on its way out has stopped.
    public func services(on deviceId: String) -> [String: Int] {
        Dictionary(uniqueKeysWithValues: services().filter { $0.deviceId == deviceId && $0.state != .off && $0.state != .moving }.map { ($0.name, $0.epoch) })
    }

    func hasServices(_ deviceId: String) -> Bool { services().contains { $0.deviceId == deviceId && $0.state != .off } }

    public func drainDeadline(_ deviceId: String) -> Int64? {
        ((try? db.rows("SELECT deadline FROM drains WHERE device_id = ?", [.text(deviceId)])) ?? []).first?["deadline"]?.int
    }

    /// Takes a device's services away at once: it was removed, or its drain ran out.
    func releaseServices(of deviceId: String, now: Int64, detail: String) throws {
        try db.run("UPDATE services SET device_id = '', epoch = epoch + 1, state = CASE WHEN state = 'off' THEN 'off' ELSE 'waiting' END, detail = ?, since = ? WHERE device_id = ?",
                   [.text(detail), .int(now), .text(deviceId)])
    }
}
