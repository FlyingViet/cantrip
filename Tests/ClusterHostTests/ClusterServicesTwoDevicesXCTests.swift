import CantripCluster
import XCTest
@testable import Cantrip

/// Services that follow health: stand-ins for the Builds page and the operations board, and Cantrip's own
/// model API, each asked for at one address while the device under it drains, hangs or has nowhere to go.
@MainActor
final class ClusterServicesTwoDevicesXCTests: TwoDevicesTestCase {
    private static let script = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Fixtures/cluster/example-service.py")
    private var home: URL { URL(fileURLWithPath: ServiceDefinition.home) }
    private var life: URL { dir.appendingPathComponent("life") }
    private var keeper: ServiceKeeper { .shared }
    private let port = AppSettings.shared.openAIEndpointPort

    override func setUp() async throws {
        AppSettings.shared.openAIEndpointEnabled = false
        try await super.setUp()
        try FileManager.default.createDirectory(at: life, withIntermediateDirectories: true)
        // A path under /Users/<name> would become each device's own; this one is the same file for both.
        let copy = dir.appendingPathComponent("example-service.py")
        if !FileManager.default.fileExists(atPath: copy.path) { try FileManager.default.copyItem(at: Self.script, to: copy) }
    }

    override func tearDown() async throws {
        AppSettings.shared.openAIEndpointEnabled = false
        AppSettings.shared.openAIEndpointPort = port
        (keeper.lastCallMs, keeper.copyEveryMs) = (45_000, 300_000)
        for id in [me, other] { _ = try? await act("cluster.uncordon.\(id)") }
        try await register([:])
        try await wait("the services to stop") { ServiceRunner.shared.reports.isEmpty && self.keeper.view().isEmpty }
        try await super.tearDown()
    }

    // MARK: Helpers

    @discardableResult
    private func act(_ action: String) async throws -> [String: Any] { try await SettingsManifest.handle(["action": action], local: true) }

    /// Drafts the services and approves them, as the owner does on the Devices page.
    private func register(_ all: [String: ServiceDefinition]) async throws {
        let file = ClusterSettings.bundles.servicesFile
        XCTAssertTrue(file.path.hasPrefix(home.path))
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(all).write(to: file)
        ClusterSettings.forgetBundles()
        if ClusterHost.shared.withKernel({ $0.serviceRegistry() }) ?? [:] != all { try await act("cluster.share") }
        XCTAssertEqual(ClusterHost.shared.withKernel { $0.serviceRegistry() }, all)
    }

    /// A free port the system never gives to an outgoing connection (it takes those from 49152 up): the cluster's
    /// own calls could otherwise hold a service's port before its address opens.
    private static func freePort() -> Int? {
        (0..<200).lazy.map { _ in Int.random(in: 20_000..<49_152) }.first { port in
            withSocket(port) { Darwin.bind($0, $1, $2) == 0 }
        }
    }

    /// Whether something accepts connections at this address.
    private static func opens(_ port: Int) -> Bool { withSocket(port) { Darwin.connect($0, $1, $2) == 0 } }

    private static func withSocket(_ port: Int, _ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Bool) -> Bool {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return false }
        defer { close(fd) }
        var at = sockaddr_in()
        at.sin_family = sa_family_t(AF_INET)
        at.sin_addr.s_addr = inet_addr("127.0.0.1")
        at.sin_port = in_port_t(port).bigEndian
        return withUnsafePointer(to: &at) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
    }

    private func service(_ kind: String, _ title: String, folder: String, requires: [String] = [], data: ServiceData? = nil) throws -> ServiceDefinition {
        ServiceDefinition(title: title, port: try XCTUnwrap(Self.freePort()), command: "/usr/bin/python3",
                          args: [dir.appendingPathComponent("example-service.py").path, kind, "{port}", folder],
                          env: ["LIFE": life.appendingPathComponent(folder.replacingOccurrences(of: "/", with: "_")).path],
                          requires: requires, data: data ?? .init(kind: .folder, path: folder))
    }

    private func ask(_ d: ServiceDefinition, _ path: String = "/", post: String? = nil, timeout: Double = 60) async throws -> (status: Int, text: String) {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(d.port)\(path)")!, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: timeout)
        if let post { r.httpMethod = "POST"; r.httpBody = Data(post.utf8) }
        let (data, response) = try await URLSession.shared.data(for: r)
        return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
    }

    private func row(_ name: String) -> ServicePlacement? { ClusterHost.shared.withKernel { $0.service(name) } ?? nil }

    private func runs(_ name: String, on device: String, seconds: Double = 40) async throws {
        try await wait("\(name) on \(device); now \(row(name).map { "\($0)" } ?? "none")", seconds: seconds) {
            self.row(name).map { $0.deviceId == device && $0.state == .running } ?? false
        }
        // It can run before its address opens: a busy port is tried again after 5 s.
        let port = try XCTUnwrap(keeper.definitions()[name]).port
        try await wait("the address of \(name) to open", seconds: seconds) { Self.opens(port) }
    }

    /// The second device knows this registry and says it could run these.
    private func ready(_ names: [String]) async throws {
        try await wait("the second device to have \(names)") {
            ClusterHost.shared.withKernel { k in k.placementView().first { $0.id == self.other }.map { d in names.allSatisfy { d.capabilities.contains("service:\($0)") } } } == true
        }
    }

    /// First and last sign of life of each process that ran a service, in order.
    private func lives(_ folder: String) throws -> [(pid: String, from: Double, to: Double)] {
        var out: [(pid: String, from: Double, to: Double)] = []
        let text = try String(contentsOf: life.appendingPathComponent(folder.replacingOccurrences(of: "/", with: "_")), encoding: .utf8)
        for line in text.split(separator: "\n") {
            let p = line.split(separator: " ")
            guard p.count == 2, let at = Double(p[1]) else { continue }
            if let i = out.firstIndex(where: { $0.pid == p[0] }) { out[i].to = at } else { out.append((String(p[0]), at, at)) }
        }
        return out.sorted { $0.from < $1.from }
    }

    private func assertNeverTwo(_ folder: String, _ count: Int, line: UInt = #line) throws {
        let all = try lives(folder)
        XCTAssertEqual(all.count, count, "\(all)", line: line)
        for (a, b) in zip(all, all.dropFirst()) { XCTAssertLessThan(a.to, b.from, "two of them ran at once: \(all)", line: line) }
    }

    /// Asks again and again until stopped; returns every answer that wasn't 200 and the longest wait for one.
    private func poll(_ d: ServiceDefinition, _ path: String) -> Task<(bad: [String], longest: Double, count: Int), Never> {
        Task {
            var bad: [String] = [], longest = 0.0, count = 0
            while !Task.isCancelled {
                let began = Date()
                do {
                    let a = try await self.ask(d, path)
                    if a.status != 200 { bad.append("\(a.status) \(a.text)") }
                } catch { if !Task.isCancelled { bad.append("\(error)") } }
                if !Task.isCancelled { longest = max(longest, Date().timeIntervalSince(began)); count += 1 }
                try? await Task.sleep(for: .milliseconds(20)) // check:allow-timer: a client that keeps asking
            }
            return (bad, longest, count)
        }
    }

    // MARK: Tests

    func testTheCommandLineDraftsAServiceAndRefusesACredential() throws {
        let made = try ClusterCLI.editServices([:], "add", ["builds", "--title", "Builds", "--port", "8796", "--data", "folder:~/Sites/example", "--env", "PORT={port}", "--requires", "macos", "--health", "/ok", "--", "/usr/bin/python3", "server.py", "--port", "{port}"])
        XCTAssertEqual(made, ["builds": ServiceDefinition(title: "Builds", port: 8796, command: "/usr/bin/python3", args: ["server.py", "--port", "{port}"], env: ["PORT": "{port}"], requires: ["macos"], health: "/ok", data: .init(kind: .folder, path: "~/Sites/example"))])
        XCTAssertEqual(try ClusterCLI.editServices(made, "remove", ["builds"]), [:])
        for bad in [["builds"], ["builds", "--port", "80", "--", "/bin/ls"], ["builds", "--port", "8796"], ["Builds", "--port", "8796", "--", "/bin/ls"], ["builds", "--port", "8796", "--data", "folder", "--", "/bin/ls"]] {
            XCTAssertThrowsError(try ClusterCLI.editServices([:], "add", bad), "\(bad)")
        }
        func problem(_ env: [String: String]) throws -> String? {
            let d = ServiceDefinition(title: "Builds", port: 8796, command: "/bin/ls", env: env)
            return ClusterBundles().serviceProblem(String(decoding: try JSONEncoder().encode(["builds": d]), as: UTF8.self))
        }
        XCTAssertNotNil(try problem(["API_TOKEN": "x"]))
        XCTAssertNil(try problem(["PORT": "8796"]))
    }

    /// Phase 4, items 1 and 2: the coordinator drains, and all three answer at their old address from the other device.
    func testADrainMovesTheServicesAndKeepsTheirAddressesAndData() async throws {
        let builds = try service("builds", "Builds", folder: "~/Sites/example-builds"), board = try service("board", "Operations board", folder: "~/example-board")
        let files = home.appendingPathComponent("Sites/example-builds")
        try FileManager.default.createDirectory(at: files, withIntermediateDirectories: true)
        for n in 1...12 { try Data(repeating: UInt8(n), count: 200_000).write(to: files.appendingPathComponent("build-\(n).ipa")) }
        try await register(["builds": builds, "board": board])
        let s = AppSettings.shared
        s.openAIEndpointPort = try XCTUnwrap(Self.freePort())
        s.openAIEndpointEnabled = true
        let api = ServiceDefinition(title: "", port: s.openAIEndpointPort)
        for name in ["builds", "board", ClusterServices.modelAPI] { try await runs(name, on: me) }
        try await ready(["builds", "board", ClusterServices.modelAPI])
        let question = #"{"model":"claude","messages":[{"role":"user","content":"Hello"}]}"#
        for row in ["one", "two"] { let a = try await ask(board, post: row); XCTAssertEqual(a.text, "saved") }
        let list = try await ask(builds).text, models = try await ask(api, "/v1/models").text
        XCTAssertTrue(list.contains("build-12.ipa"))
        let before = try await ask(api, "/v1/chat/completions", post: question)
        XCTAssertTrue(before.text.contains("desk-a heard: Hello"), before.text)
        let hereFolder = try await ask(builds, "/where").text

        let polls = [poll(builds, "/"), poll(board, "/"), poll(api, "/v1/models")]
        // Each of its answers has begun and isn't whole for 0.4 s, so a service that stops meets one.
        let slow = poll(builds, "/slow")
        let began = Date()
        try await act("cluster.drain.\(me)")
        for name in ["builds", "board", ClusterServices.modelAPI] { try await runs(name, on: other, seconds: 60) }
        let mine = me
        try await wait("the drained state") { ClusterHost.shared.withKernel { $0.device(mine)?.state == .drained } == true }
        let took = Date().timeIntervalSince(began)
        XCTAssertLessThan(took, 60)
        // An open Settings page reloads when the tab list it polls names another revision.
        try await wait("the tab list to name the new revision", seconds: 5) {
            try await self.request("GET", "sessions").json["settingsRevision"] as? String == SettingsManifest.revision()
        }

        let after = try await (ask(builds), ask(builds, "/build-7.ipa"), ask(builds, "/where"), ask(board), ask(api, "/v1/models"), ask(api, "/v1/chat/completions", post: question))
        XCTAssertEqual(after.0.text, list)
        XCTAssertEqual(after.1.text.utf8.count, 200_000)
        XCTAssertNotEqual(after.2.text, hereFolder)
        XCTAssertTrue(after.2.text.hasPrefix(there.path), after.2.text)
        XCTAssertEqual(after.3.text, #"["one", "two"]"#)
        func names(_ text: String) throws -> [String] { ((try JSONSerialization.jsonObject(with: Data(text.utf8)) as? [String: Any])?["data"] as? [[String: Any]] ?? []).compactMap { $0["id"] as? String } }
        XCTAssertEqual(try names(after.4.text), try names(models))
        XCTAssertTrue(try names(models).contains("auto"))
        XCTAssertTrue(after.5.text.contains("desk-b heard: Hello"), after.5.text)
        let saved = try await ask(board, post: "three")
        XCTAssertEqual(saved.text, "saved")

        // Back again, with what changed over there.
        try await act("cluster.uncordon.\(me)")
        for name in ["builds", "board", ClusterServices.modelAPI] {
            try await wait("a free \(name)") { (try? await self.act("cluster.serviceMove.\(name).\(self.me)")) != nil }
            try await runs(name, on: me)
        }
        let rows = try await ask(board)
        XCTAssertEqual(rows.text, #"["one", "two", "three"]"#)
        slow.cancel()
        let begun = await slow.value
        XCTAssertEqual(begun.bad, [], "an answer that had begun was cut short")
        XCTAssertGreaterThan(begun.count, 2)
        var longest = 0.0
        for p in polls {
            p.cancel()
            let r = await p.value
            XCTAssertEqual(r.bad, [])
            XCTAssertGreaterThan(r.count, 10)
            longest = max(longest, r.longest)
        }
        XCTAssertLessThan(longest, 60)
        try assertNeverTwo("~/Sites/example-builds", 3)
        try assertNeverTwo("~/example-board", 3)
        print("SERVICES: drained in \(took) s; the longest wait of a caller was \(longest) s")
    }

    /// A device that hangs is as good as gone: its programs end by their lease before another device starts them.
    func testAHungDeviceLosesItsServicesBeforeAnotherStartsThem() async throws {
        keeper.copyEveryMs = 1_000
        let board = try service("board", "Operations board", folder: "~/example-hung")
        try await register(["hung": board])
        try await runs("hung", on: me)
        try await ready(["hung"])
        try await wait("the move") { (try? await self.act("cluster.serviceMove.hung.\(self.other)")) != nil }
        try await runs("hung", on: other)
        let saved = try await ask(board, post: "kept")
        XCTAssertEqual(saved.status, 200)
        let at = ClusterSettings.now()
        try await wait("a copy of it here") { (self.row("hung")?.copiedAt ?? 0) > at }

        let pid = Self.shared!.second.processIdentifier
        XCTAssertEqual(kill(pid, SIGSTOP), 0)
        defer { kill(pid, SIGCONT) }
        let began = Date()
        try await runs("hung", on: me, seconds: 70)
        let took = Date().timeIntervalSince(began)
        let rows = try await ask(board)
        XCTAssertEqual(rows.text, #"["kept"]"#)
        try assertNeverTwo("~/example-hung", 3)
        XCTAssertEqual(kill(pid, SIGCONT), 0)
        try await wait("the second device again") { ClusterRelay.shared.isOnline(self.other) }
        try await Task.sleep(for: .seconds(4)) // check:allow-timer: whatever it would start again shows in this time
        XCTAssertEqual(row("hung")?.deviceId, me)
        try assertNeverTwo("~/example-hung", 3)
        print("SERVICES: taken over \(took) s after the device hung")
    }

    /// Phase 4, items 3 and 4: nobody else can sign, or has the private data, so nobody else starts them.
    func testAServiceWithNowhereToGoSaysSoAndStartsNowhere() async throws {
        keeper.lastCallMs = 600_000
        let signs = try service("builds", "Signs", folder: "~/example-signs", requires: ["signing"])
        let simulates = try service("builds", "Simulates", folder: "~/example-simulates", requires: ["simulator"])
        let secret = try service("builds", "Private", folder: "~/example-private", data: .init(kind: .device, device: me))
        let thereHome = there.appendingPathComponent("cantrip-xctest-home-b") // `TwoDevicesTestCase.Cluster.start` names it.
        for name in ["signs", "simulates", "private"] {
            try FileManager.default.createDirectory(at: home.appendingPathComponent("example-\(name)"), withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: thereHome.appendingPathComponent("example-\(name)"), withIntermediateDirectories: true)
        }
        let all = ["signs": signs, "simulates": simulates, "private": secret]
        try await register(all)
        for name in all.keys { try await runs(name, on: me) }
        try await ready(Array(all.keys)) // Its programs are there too: only the requirement is not.
        keeper.gateway.holdSeconds = 1
        defer { keeper.gateway.holdSeconds = 45 }
        for name in all.keys {
            do { try await act("cluster.serviceMove.\(name).\(other)"); XCTFail("\(name) may not go there") } catch {}
        }
        try await act("cluster.drain.\(me)")
        for (name, why) in ["signs": "desk-b has no signing", "simulates": "desk-b has no simulator", "private": "desk-b doesn't have its data"] {
            try await wait("\(name) to have no host") { self.row(name)?.state == .noHost }
            let detail = try XCTUnwrap(row(name)).detail, answer = try await ask(try XCTUnwrap(all[name]))
            XCTAssertTrue(detail.hasPrefix("No eligible host") && detail.contains(why), detail)
            XCTAssertEqual(answer.status, 503)
            XCTAssertTrue(answer.text.contains("No eligible host"), answer.text)
            let status = try XCTUnwrap(TestCluster.fields(SettingsManifest.manifest(local: true))["cluster.service.\(name).status"]?["value"] as? String)
            XCTAssertTrue(status.hasPrefix("No eligible host") && status.contains(why), status)
        }
        for name in all.keys { XCTAssertEqual(try lives("~/example-\(name)").count, 1) }
        try await act("cluster.uncordon.\(me)")
        for (name, d) in all {
            try await runs(name, on: me)
            let answer = try await ask(d)
            XCTAssertEqual(answer.status, 200)
            try assertNeverTwo("~/example-\(name)", 2)
        }
    }
}
