import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// Home's data on every main device (docs/cluster.md), on a throwaway cluster of two hosts and the real Linux member with
/// the storage role: a takeover loses neither the conversation nor the memory, and the storage box can't read its copy.
@MainActor
final class ClusterHomeCopyTwoDevicesXCTests: TwoDevicesTestCase {
    private var host: ClusterHost { .shared }
    private let home = ChatSession.cantripHomeID.uuidString
    private var box: Process?

    override func tearDown() async throws {
        box?.terminate()
        if let run = testRun, run.totalFailureCount > 0, Self.shared != nil {
            print("STORAGE MEMBER:", text(dir.appendingPathComponent("box.log")).suffix(4_000))
            for url in [CantripPaths.appSupport.deletingLastPathComponent().deletingLastPathComponent(), theirHome] {
                print("HOME-COPY LOG:", text(url.appendingPathComponent("Library/Logs/Cantrip.log")).split(separator: "\n").filter { $0.contains("home-copy") }.suffix(30).joined(separator: "\n"))
            }
        }
        if Self.shared != nil {
            _ = try? host.withKernel { try $0.setHomeCopy(false) }
            ClusterSettings.refresh()
        }
        try await super.tearDown()
    }

    private func text(_ url: URL) -> String { (try? String(contentsOf: url, encoding: .utf8)) ?? "" }
    private var theirHome: URL { there.appendingPathComponent("cantrip-xctest-home-b") }
    private var theirs: URL { theirHome.appendingPathComponent("Library/Application Support/Cantrip/cluster") }
    private var sealed: URL { dir.appendingPathComponent("box/home-copy") }
    private func kernel() -> ClusterKernel? {
        let file = theirs.appendingPathComponent("kernel.sqlite").path
        return ClusterKernel.exists(file) ? try? ClusterKernel(path: file) : nil
    }
    private func tell(_ what: [String: Any]) throws { try JSONSerialization.data(withJSONObject: what).write(to: there.appendingPathComponent("change"), options: .atomic) }

    /// As an app asks for it, on either device.
    private func shown(on port: Int, _ token: String) async throws -> String {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(home)")!, timeoutInterval: 20)
        r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        return String(decoding: try await URLSession.shared.data(for: r).0, as: UTF8.self)
    }
    private func shownThere() async throws -> String {
        try await shown(on: device.port + 1, text(theirs.deletingLastPathComponent().appendingPathComponent("remote-token")).trimmingCharacters(in: .whitespacesAndNewlines))
    }
    private func say(_ words: String, on port: Int, _ token: String) async throws -> (status: Int, json: [String: Any]) {
        var r = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/api/v1/sessions/\(home)/messages?ack=compact")!, timeoutInterval: 60)
        r.httpMethod = "POST"
        r.setValue("Bearer \(token)", forHTTPHeaderField: "authorization")
        r.setValue("application/json", forHTTPHeaderField: "content-type")
        r.httpBody = try JSONSerialization.data(withJSONObject: ["text": words, "clientMessageID": UUID().uuidString])
        let (data, response) = try await URLSession.shared.data(for: r)
        return ((response as! HTTPURLResponse).statusCode, (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] ?? [:])
    }

    /// The Linux member as its container runs it, joined by the owner with the storage role.
    private func startBox() async throws {
        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Clients/CantripGatewayMac/windows")
        guard let path = ["/opt/homebrew/opt/node@22/bin/node", "/opt/homebrew/bin/node", "/usr/local/bin/node"].first(where: { FileManager.default.isExecutableFile(atPath: $0) }),
              FileManager.default.fileExists(atPath: sources.appendingPathComponent("node_modules/esbuild").path) else { throw XCTSkip("The Linux member needs Node.js and `npm ci` in Clients/CantripGatewayMac/windows.") }
        let log = dir.appendingPathComponent("box.log"), bundle = dir.appendingPathComponent("box-build")
        FileManager.default.createFile(atPath: log.path, contents: nil)
        let build = Process()
        (build.executableURL, build.arguments, build.currentDirectoryURL) = (URL(fileURLWithPath: path), ["scripts/build-member.mjs", bundle.path], sources)
        build.environment = ProcessInfo.processInfo.environment.merging(["CANTRIP_MEMBER_BUILD": "v0.0.0"]) { $1 }
        (build.standardOutput, build.standardError) = (try FileHandle(forWritingTo: log), FileHandle.nullDevice)
        try build.run()
        build.waitUntilExit()
        XCTAssertEqual(build.terminationStatus, 0)
        let box = Process(), out = try FileHandle(forWritingTo: log)
        try out.seekToEnd()
        (box.executableURL, box.arguments, box.standardOutput, box.standardError) = (URL(fileURLWithPath: path), [bundle.appendingPathComponent("cantrip-member.cjs").path, "run"], out, out)
        box.environment = ProcessInfo.processInfo.environment.merging(["CANTRIP_MEMBER_DIR": dir.appendingPathComponent("box").path, "CANTRIP_MEMBER_PORT": "\(device.port + 7)", "CANTRIP_MEMBER_ID": "box",
                                                                       "CANTRIP_MEMBER_NAME": "box", "CANTRIP_MEMBER_STORAGE": "1", "CANTRIP_JOIN_ADDRESS": "http://127.0.0.1:\(device.port)"]) { $1 }
        try box.run()
        self.box = box
        var code = ""
        try await wait("the storage member's request") {
            code = self.text(log).components(separatedBy: "Confirmation code: ").dropFirst().first.map { String($0.prefix { !$0.isWhitespace }) } ?? ""
            return !code.isEmpty
        }
        let action = try XCTUnwrap(TestCluster.fields(SettingsManifest.manifest(local: true)).keys.first { $0.hasPrefix("cluster.approve.") })
        _ = try await SettingsManifest.handle(["action": action, "approval": ["code": code]], local: true)
        try await wait("the storage member") { self.host.withKernel { $0.device("box").map { $0.tier == .linuxMember && $0.roles.contains(.storage) && $0.state != .removed } == true } == true }
    }

    /// What a copy on disk says, in the clear: only with a key it was sealed to.
    private func opened(_ folder: URL, _ device: String, _ key: DeviceKeyPair) throws -> String? {
        let objects = HomeCopyObjects(folder)
        guard let meta = objects.meta, let key = HomeCopy.openKey(meta, device, key) else { return nil }
        return try objects.after(0, most: .max).map { r in
            switch try HomeCopy.open(Data(contentsOf: objects.file(r.n)), r, log: meta.log, key: key) {
            case .file(let path, _, _, let data): return path + "\n" + String(decoding: data, as: UTF8.self)
            case .rows(let data): return String(decoding: data, as: UTF8.self)
            case .gone(let path): return "gone " + path
            }
        }.joined(separator: "\n")
    }
    private func key(_ file: URL) throws -> DeviceKeyPair { try JSONDecoder().decode(DeviceKeyPair.self, from: Data(contentsOf: file)) }
    private func head(_ folder: URL) -> Int { HomeCopyObjects(folder).report.map { $0.whole ? $0.n : 0 } ?? 0 }

    private func makeStandby() async throws {
        try host.withKernel { try $0.requestProbe(self.other) }
        try await wait("its address") { self.host.withKernel { $0.device(self.other).flatMap(Succession.address) } ?? nil != nil }
        let key = try host.deviceKey()
        _ = try host.withKernel { k in try ClusterCLI.standby(k, self.other, now: ClusterSettings.now()) { (k.device(k.coordinatorId ?? "")!, key) } }
        ClusterSettings.refresh()
    }

    func testATakeoverKeepsHomesConversationAndMemory() async throws {
        let me = me, here = dir.appendingPathComponent("a/memory"), other = there.appendingPathComponent("memory")
        try FileManager.default.createDirectory(at: here.appendingPathComponent("notes"), withIntermediateDirectories: true)
        try "The boat is called Marigold.\n".write(to: here.appendingPathComponent("MEMORY.md"), atomically: true, encoding: .utf8)
        try await wait("desk-b without a copy") { !FileManager.default.fileExists(atPath: self.theirs.appendingPathComponent("home-copy-on").path) }
        // Something of its own that desk-b would lose if the copy simply took its place.
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: true)
        try "Only on desk-b.\n".write(to: other.appendingPathComponent("own.md"), atomically: true, encoding: .utf8)
        let had = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = had }
        let before = try await say("Remember the word periwinkle", on: device.port, device.token)
        XCTAssertEqual(before.status, 202, "\(before.json)")
        XCTAssertNil(before.json["copied"], "nothing is copied, nothing is said about it")
        XCTAssertFalse(FileManager.default.fileExists(atPath: host.folder.appendingPathComponent("home-log").path))
        try await wait("its answer") { !self.device.manager.homeSession.isStreaming && self.device.manager.homeSession.messages.count >= 2 }

        try await startBox()
        try await makeStandby()
        // What `cantrip cluster home-copy on` does after the owner confirmed it.
        try host.withKernel { try $0.setHomeCopy(true) }
        ClusterSettings.refresh()
        try await wait("the first copy on desk-b") { self.head(self.theirs.appendingPathComponent("home-copy")) > 0 }
        try await wait("the first copy on the storage member") { self.head(self.sealed) > 0 }
        XCTAssertFalse(FileManager.default.fileExists(atPath: other.appendingPathComponent("own.md").path))
        XCTAssertTrue((FileManager.default.enumerator(at: theirs.appendingPathComponent("home-before"), includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).contains { $0.lastPathComponent == "own.md" }, "kept aside")

        // A message is acknowledged once the other host has it; a note follows within seconds.
        let said = try await say("Remember the word heliotrope", on: device.port, device.token)
        XCTAssertEqual(said.status, 202)
        XCTAssertEqual(said.json["copied"] as? Bool, true, "\(said.json)")
        XCTAssertTrue(try XCTUnwrap(opened(theirs.appendingPathComponent("home-copy"), self.other, key(theirs.appendingPathComponent("device-key.json")))).contains("heliotrope"), "it is on desk-b when the app hears yes")
        try "The spare key is under the anvil.\n".write(to: here.appendingPathComponent("notes/keys.md"), atomically: true, encoding: .utf8)
        try await wait("the note on desk-b") { self.text(other.appendingPathComponent("notes/keys.md")).contains("anvil") }
        XCTAssertFalse(FileManager.default.isWritableFile(atPath: other.appendingPathComponent("notes/keys.md").path), "one device writes the memory")
        print("HOME COPY: message and memory note written on the head are on the second host: copied=\(said.json["copied"] ?? "nil"), note=\(text(other.appendingPathComponent("notes/keys.md")).trimmingCharacters(in: .newlines))")

        // The storage member has all of it and can read none of it.
        try await wait("everything on the storage member") { self.head(self.sealed) >= HomeCopyObjects(self.host.folder.appendingPathComponent("home-log")).head }
        let boxKey = try key(try XCTUnwrap((FileManager.default.enumerator(at: dir.appendingPathComponent("box"), includingPropertiesForKeys: nil)?.allObjects as? [URL])?.first { $0.lastPathComponent == "device-key.json" }))
        let meta = try XCTUnwrap(HomeCopyObjects(sealed).meta), all = FileManager.default.enumerator(at: dir.appendingPathComponent("box"), includingPropertiesForKeys: [.isRegularFileKey])
        XCTAssertEqual(Set(meta.keys.keys), [me, self.other], "a key for each host, none for the storage member")
        var files = 0, readable = 0
        while let url = all?.nextObject() as? URL {
            guard let data = try? Data(contentsOf: url) else { continue }
            files += 1
            let found = ["periwinkle", "heliotrope", "anvil", "Marigold", "MEMORY.md", "keys.md"].filter { data.range(of: Data($0.utf8)) != nil }
            XCTAssertEqual(found, [], "readable in \(url.lastPathComponent)")
            if !found.isEmpty { readable += 1 }
        }
        XCTAssertNil(try opened(sealed, "box", boxKey))
        for holder in [me, self.other] { XCTAssertNil(try opened(sealed, holder, boxKey), "another device's key doesn't open for it") }
        let plain = try XCTUnwrap(opened(sealed, me, host.deviceKey()), "a host's key opens the very same files")
        for word in ["periwinkle", "heliotrope", "anvil", "Marigold", "MEMORY.md", "keys.md"] { XCTAssertTrue(plain.contains(word), word) }
        print("HOME COPY: storage-only member holds \(files) files, \(readable) readable without a host key; opened with its own key: \(try opened(sealed, "box", boxKey) == nil ? "nothing" : "yes"); a host key opens them: \(plain.contains("anvil"))")

        // desk-b takes over from this device.
        try await wait("the cluster's copy there") { FileManager.default.fileExists(atPath: self.theirs.appendingPathComponent("standby.sqlite").path) }
        try tell(["promote": true])
        try await wait("Home on desk-b", seconds: 90) { self.kernel().map { $0.coordinatorId == self.other && $0.homeCopyEpoch == $0.coordinatorEpoch } == true }
        try await wait("this device to follow") { !self.host.hasCluster && ClusterSettings.membership?.coordinatorId == self.other && HomeRole.refusal != nil }
        var there = try await shownThere()
        XCTAssertTrue(there.contains("periwinkle") && there.contains("heliotrope"), there)
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: other.appendingPathComponent("MEMORY.md").path))
        // Only the head takes messages for Home and writes the memory.
        let refused = try await say("Is anybody here?", on: device.port, device.token)
        XCTAssertEqual(refused.status, 503)
        XCTAssertTrue("\(refused.json)".contains("Home is on"), "\(refused.json)")
        try await wait("a copy of desk-b's log here", seconds: 60) { HomeCopyObjects(HomeCopyReceiver.folder(self.host)).meta?.by == self.other && self.head(HomeCopyReceiver.folder(self.host)) > 0 }
        try await wait("the memory here to be a copy") { !FileManager.default.isWritableFile(atPath: here.appendingPathComponent("MEMORY.md").path) }

        // Written on that head, which then loses power.
        let token = text(theirs.deletingLastPathComponent().appendingPathComponent("remote-token")).trimmingCharacters(in: .whitespacesAndNewlines)
        let last = try await say("Remember the word vermilion", on: device.port + 1, token)
        XCTAssertEqual(last.status, 202, "\(last.json)")
        XCTAssertEqual(last.json["copied"] as? Bool, true, "\(last.json)")
        try "The meeting is on the pontoon.\n".write(to: other.appendingPathComponent("notes/meeting.md"), atomically: true, encoding: .utf8)
        try await wait("the note here") { self.text(here.appendingPathComponent("notes/meeting.md")).contains("pontoon") }
        try await wait("the cluster's copy here") { ClusterSettings.member.copy.position != nil }
        Self.shared!.kill()
        let copy = ClusterSettings.member.copy
        var p = try copy.promotion(signerId: me, now: ClusterSettings.now())
        p.signature = try host.sign(ClusterText.promotion(p))
        try copy.promote(p, now: ClusterSettings.now())
        ClusterSettings.member.reload()
        ClusterSettings.refresh()
        XCTAssertNotNil(HomeRole.refusal, "Home isn't open before the copy is")
        try await wait("Home here", seconds: 90) { HomeRole.refusal == nil }
        there = try await shown(on: device.port, device.token)
        for word in ["periwinkle", "heliotrope", "vermilion"] { XCTAssertTrue(there.contains(word), "\(word): \(there)") }
        let note = text(here.appendingPathComponent("notes/meeting.md"))
        XCTAssertTrue(note.contains("pontoon"))
        XCTAssertTrue(FileManager.default.isWritableFile(atPath: here.appendingPathComponent("notes/meeting.md").path))
        print("HOME COPY: head killed; the new head shows the message (\(there.contains("vermilion"))) and the memory note: \(note.trimmingCharacters(in: .newlines))")
        try await wait("Home to take messages again") { try await self.say("Still here?", on: self.device.port, self.device.token).status == 202 }

        // Started again it is a member: Home stays shut there, and its memory is a copy.
        try Self.shared!.start()
        try await wait("desk-b as a member", seconds: 60) { ClusterRelay.shared.isOnline(self.other) && self.kernel() == nil }
        let again = try await say("Is anybody here?", on: device.port + 1, token)
        XCTAssertNotEqual(again.status, 202, "two heads")
        try await wait("its new copy", seconds: 60) { HomeCopyObjects(self.theirs.appendingPathComponent("home-copy")).meta?.by == me && self.head(self.theirs.appendingPathComponent("home-copy")) > 0 }
    }

    /// The negative control: the same takeover with the copy off. What the test above asks of the new head fails here.
    func testWithoutTheCopyTheNewHeadHasNeither() async throws {
        let here = dir.appendingPathComponent("a/memory"), there = there.appendingPathComponent("memory"), had = AppSettings.shared.cantripHomeEnabled
        AppSettings.shared.cantripHomeEnabled = true
        defer { AppSettings.shared.cantripHomeEnabled = had }
        let said = try await say("Remember the word saffron", on: device.port, device.token)
        XCTAssertEqual(said.status, 202)
        try FileManager.default.createDirectory(at: here, withIntermediateDirectories: true)
        try "The ladder is in the orchard.\n".write(to: here.appendingPathComponent("ladder.md"), atomically: true, encoding: .utf8)
        try await wait("its answer") { !self.device.manager.homeSession.isStreaming && self.device.manager.homeSession.messages.contains { $0.text.contains("saffron") } }
        try await makeStandby()
        try await wait("the cluster's copy there") { FileManager.default.fileExists(atPath: self.theirs.appendingPathComponent("standby.sqlite").path) }
        try tell(["promote": true])
        try await wait("desk-b as the main device", seconds: 90) { self.kernel()?.coordinatorId == self.other }
        let shown = try await shownThere(), note = text(there.appendingPathComponent("ladder.md"))
        XCTAssertTrue(shown.contains("\"messages\"") || shown.contains("session not found"), "it did answer: \(shown)") // Home may be off there.
        XCTExpectFailure("without the copy a takeover leaves both behind") {
            XCTAssertTrue(shown.contains("saffron"), "the message isn't on the new head")
            XCTAssertTrue(note.contains("orchard"), "the memory note isn't on the new head")
        }
        print("HOME COPY CONTROL: the copy off, the new head shows the message (\(shown.contains("saffron"))) and the memory note (\(note.contains("orchard")))")
        // The next test gets a cluster of its own.
        Self.shared!.end()
        Self.shared = nil
    }

    func testAPeerOutsideTheClusterGetsNothing() async throws {
        try host.withKernel { try $0.setHomeCopy(true) }
        ClusterSettings.refresh()
        try await wait("the copy") { self.head(self.theirs.appendingPathComponent("home-copy")) > 0 }
        let log = try XCTUnwrap(HomeCopyObjects(host.folder.appendingPathComponent("home-log")).meta?.log), body = try JSONSerialization.data(withJSONObject: ["nonce": "n", "log": "", "n": 0])
        func ask(_ method: String, _ path: String, as id: String?, _ key: DeviceKeyPair, _ extra: [String: String] = [:]) async throws -> (Int, String) {
            var r = URLRequest(url: URL(string: "http://127.0.0.1:\(device.port)\(path)")!, timeoutInterval: 30)
            r.httpMethod = method
            if method == "POST" { r.httpBody = body }
            if let id {
                let now = Int64(Date().timeIntervalSince1970 * 1_000), nonce = ClusterCrypto.randomNonceText()
                let text = try ClusterText.requestAuth(deviceId: id, method: method, path: path, timestamp: now, nonce: nonce, bodyHash: ClusterCrypto.hashHex(method == "POST" ? String(decoding: body, as: UTF8.self) : ""))
                for (k, v) in ["x-cantrip-device": id, "x-cantrip-ts": "\(now)", "x-cantrip-nonce": nonce, "x-cantrip-signature": ClusterCrypto.sign(text, secretKey: key.secretKey)] { r.setValue(v, forHTTPHeaderField: k) }
            }
            for (k, v) in extra { r.setValue(v, forHTTPHeaderField: k) }
            let (data, response) = try await URLSession.shared.data(for: r)
            return ((response as! HTTPURLResponse).statusCode, String(decoding: data, as: UTF8.self))
        }
        var throughPublic: Set<Int> = []
        let stranger = ClusterCrypto.generateDeviceKey(), theirKey = try key(theirs.appendingPathComponent("device-key.json"))
        for (method, path) in [("POST", HomeCopy.route), ("GET", "\(HomeCopy.route)/\(log)/1/0"), ("POST", "\(HomeCopy.route)/give"), ("POST", "\(HomeCopy.route)/exchange")] {
            for (id, extra) in [(nil, [:]), ("stranger", [:]), (other, [:]), (nil, ["authorization": "Bearer \(device.token)"])] as [(String?, [String: String])] {
                let (status, text) = try await ask(method, path, as: id, stranger, extra)
                XCTAssertTrue([401, 403].contains(status), "\(method) \(path) as \(id ?? "nobody"): \(status) \(text)")
                XCTAssertFalse(text.contains("payload") || text.contains("\"data\""), text)
            }
            // A member itself, come in through a public address.
            for extra in [["tailscale-funnel-request": "?1"], ["x-forwarded-for": "8.8.8.8"]] {
                let (status, _) = try await ask(method, path, as: other, theirKey, extra)
                XCTAssertEqual(status, 403, "\(extra)")
                throughPublic.insert(status)
            }
        }
        let refused = try await ask("GET", "\(HomeCopy.route)/\(log)/1/0", as: "stranger", stranger)
        let member = try await ask("GET", "\(HomeCopy.route)/\(log)/1/0", as: other, theirKey)
        XCTAssertEqual(member.0, 200, "the same question from a member is answered: \(member.1)")
        print("HOME COPY: peer outside the cluster got \(refused.0); a member got \(member.0); a member through a public address got \(throughPublic.sorted().map(String.init).joined(separator: ", "))")
    }
}
