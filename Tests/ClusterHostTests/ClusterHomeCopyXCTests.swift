import CantripCluster
import CryptoKit
import XCTest
@testable import Cantrip

/// The parts of Home's copy (docs/cluster.md, "Home's data on every main device") on databases and folders of their own.
@MainActor
final class ClusterHomeCopyXCTests: XCTestCase {
    private var c: TestCluster!
    private var stores: [StateStore] = []
    private let home = ChatSession.cantripHomeID
    private let fm = FileManager.default

    override func setUp() async throws { c = try await TestCluster.make() }
    override func tearDown() async throws {
        stores.forEach { $0.close() }
        stores = []
        c.tearDown()
    }

    private func store(_ name: String) throws -> StateStore {
        let made = try StateStore(url: c.dir.appendingPathComponent("\(name)/state.sqlite"), blobInlineLimit: 1_024)
        stores.append(made)
        return made
    }
    private func write(_ text: String, _ url: URL) throws {
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }
    private func text(_ url: URL) -> String? { try? String(contentsOf: url, encoding: .utf8) }
    private func said(_ s: StateStore, _ session: UUID) throws -> [String] { try s.loadMessages(sessionID: session).map(\.text) }

    /// The head's data, and the source that copies it.
    private func source(_ s: StateStore) -> HomeCopySource {
        let memory = c.dir.appendingPathComponent("a/memory"), out = HomeCopySource(c.host) { memory }
        out.home = c.dir.appendingPathComponent("a/home-lists")
        out.state = { s }
        return out
    }
    private var memory: URL { c.dir.appendingPathComponent("a/memory") }
    private var lists: URL { c.dir.appendingPathComponent("a/home-lists") }

    // MARK: The seal

    func testAnObjectOpensOnlyAsWhatItWasSealedAs() throws {
        let key = SymmetricKey(size: .bits256), item = HomeCopy.Item.file(path: "memory/notes/a.md", mode: 0o600, modified: 5, Data("anvil".utf8))
        let sealed = try HomeCopy.seal(item, 7, drops: [3], live: 4, log: "one", key: key)
        XCTAssertNil(sealed.range(of: Data("anvil".utf8)))
        XCTAssertNil(sealed.range(of: Data("notes/a.md".utf8)), "nor is its name")
        let right = HomeCopy.Record(n: 7, size: sealed.count, hash: HomeCopy.hash(sealed), drops: [3])
        XCTAssertEqual(try HomeCopy.open(sealed, right, log: "one", key: key), item)
        var other = right; other.n = 8
        var fewer = right; fewer.drops = []
        var bent = sealed; bent[bent.count / 2] ^= 1
        XCTAssertThrowsError(try HomeCopy.open(sealed, other, log: "one", key: key), "another number")
        XCTAssertThrowsError(try HomeCopy.open(sealed, fewer, log: "one", key: key), "what it replaces was changed")
        XCTAssertThrowsError(try HomeCopy.open(sealed, right, log: "two", key: key), "another log")
        XCTAssertThrowsError(try HomeCopy.open(sealed, right, log: "one", key: SymmetricKey(size: .bits256)), "another key")
        XCTAssertThrowsError(try HomeCopy.open(bent, right, log: "one", key: key), "one bit")
        for path in ["memory/../../x", "/etc/passwd", "memory", "elsewhere/x", "memory//x"] {
            XCTAssertFalse(HomeCopy.isSafe(path), path)
            let bad = try HomeCopy.seal(.file(path: path, mode: 0o600, modified: 0, Data()), 7, drops: [3], live: 4, log: "one", key: key)
            XCTAssertThrowsError(try HomeCopy.open(bad, right, log: "one", key: key), path)
        }
    }

    // MARK: Where it may go

    /// The public scan refuses written-out home addresses, made up or not.
    private func ip(_ parts: Int...) -> String { parts.map(String.init).joined(separator: ".") }

    func testOnlyTheOwnNetworkCounts() {
        for own in ["127.0.0.1", "localhost", "::1", "[fd7a:115c:a1e0::1]", ip(192, 168, 1, 20), ip(10, 0, 0, 4), ip(172, 16, 0, 1), ip(172, 31, 9, 9), ip(100, 64, 0, 1), ip(100, 127, 3, 4), "desk.example.ts.net", "desk.local", "fe80::1"] { XCTAssertTrue(HomeCopy.isOwnNetwork(own), own) }
        for outside in ["8.8.8.8", ip(172, 32, 0, 1), ip(172, 15, 0, 1), ip(100, 63, 0, 1), ip(100, 128, 0, 1), ip(192, 169, 1, 1), "example.com", "ts.net.example.com", "2001:db8::1", "10.0.0", ip(10, 0, 0, 256), "\(ip(10, 0, 0, 1)).example.com", "fdic.example", ""] { XCTAssertFalse(HomeCopy.isOwnNetwork(outside), outside) }
        XCTAssertFalse(HomeCopy.isPublic([:]))
        XCTAssertFalse(HomeCopy.isPublic(["x-forwarded-for": ip(100, 101, 1, 2)]), "Tailscale's own proxy, for a device of the tailnet")
        for headers in [["tailscale-funnel-request": "?1"], ["x-forwarded-for": "8.8.8.8"], ["x-forwarded-for": "\(ip(192, 168, 1, 2)), 8.8.8.8"], ["x-forwarded-for": "unknown"]] { XCTAssertTrue(HomeCopy.isPublic(headers), "\(headers)") }
    }

    func testOnlyHostsAndStorageMembersMayKeepIt() throws {
        var d = try XCTUnwrap(c.host.withKernel { $0.device("desk-b") } ?? nil)
        XCTAssertTrue(HomeCopyFeed.mayKeep(d))
        (d.tier, d.roles) = (.linuxMember, [.executor])
        XCTAssertFalse(HomeCopyFeed.mayKeep(d))
        d.roles = [.executor, .storage]
        XCTAssertTrue(HomeCopyFeed.mayKeep(d))
    }

    // MARK: Off

    func testWithoutTheCopyNothingIsWatchedKeptOrSaid() throws {
        let s = try store("single")
        try s.saveMessages(sessionID: home, messages: [ChatMessage(role: .user, text: "hello")])
        var answers: [Bool?] = []
        HomeCopyFeed.shared.confirm(s) { answers.append($0) }
        XCTAssertEqual(answers, [nil], "answered at once, on this thread")
        ClusterSettings.refresh()
        XCTAssertNil(HomeRole.refusal)
        XCTAssertFalse(HomeRole.memoryIsCopy)
        for name in ["home-log", "home-copy", "home-copy-on"] { XCTAssertFalse(fm.fileExists(atPath: c.host.folder.appendingPathComponent(name).path), name) }
        func triggers() throws -> Int {
            var n = 0
            try s.database.query("SELECT 1 FROM sqlite_master WHERE name LIKE 'home_copy%'") { _ in n += 1 }
            return n
        }
        XCTAssertEqual(try triggers(), 0)
        try source(s).watch()
        XCTAssertGreaterThan(try triggers(), 10, "control: with it there are some")
        try HomeCopySource.unwatch(s.database)
        XCTAssertEqual(try triggers(), 0, "turned off, they are gone again")
    }

    // MARK: From one device to the other

    private func copy(_ from: HomeCopySource, to name: String = "home-copy") throws -> HomeCopyObjects {
        let to = c.host.folder.appendingPathComponent(name)
        try? fm.removeItem(at: to)
        try fm.copyItem(at: from.objects.folder, to: to)
        return HomeCopyObjects(to)
    }

    func testANewMainDeviceHasTheCopyAndLosesNothingOfItsOwn() throws {
        let a = try store("a-state"), tab = UUID(), long = String(repeating: "a long answer ", count: 400)
        let first = ChatMessage(role: .user, text: "periwinkle"), answer = ChatMessage(role: .assistant, text: long)
        try a.saveMessages(sessionID: home, messages: [first, answer], sessionTitle: "Home")
        try a.saveMessages(sessionID: tab, messages: [ChatMessage(role: .user, text: "a project's tab")], sessionTitle: "Project")
        try a.saveTasks([CantripHomeTask(title: "Water the plants", prompt: "Say so", schedule: CantripHomeSchedule(kind: .once, summary: "Once", timeZone: "UTC"))])
        try write("The boat is called Marigold.", memory.appendingPathComponent("MEMORY.md"))
        try write("old", memory.appendingPathComponent("notes/gone.md"))
        try write("[1]", lists.appendingPathComponent("rules.json"))
        try write("secret-list", lists.appendingPathComponent("firewall-allowlist.json"))
        let from = source(a)
        try from.pump(.all)
        XCTAssertEqual(from.objects.report?.whole, true)
        // After the first copy, only what changes.
        let before = from.objects.head
        try from.pump(.all)
        XCTAssertEqual(from.objects.head, before, "nothing changed, nothing is added")
        try a.saveMessages(sessionID: home, messages: [first, answer, ChatMessage(role: .user, text: "heliotrope")])
        try fm.removeItem(at: memory.appendingPathComponent("notes/gone.md"))
        try write("The spare key is under the anvil.", memory.appendingPathComponent("notes/keys.md"))
        XCTAssertTrue(from.hasRows())
        try from.pump(.all)
        XCTAssertFalse(from.hasRows())
        XCTAssertGreaterThan(from.objects.head, before)

        // The other device, which had a Home, a memory and lists of its own.
        let b = try store("b-state"), mine = c.dir.appendingPathComponent("b-memory"), myLists = c.dir.appendingPathComponent("b-lists"), aside = c.dir.appendingPathComponent("aside")
        try b.saveMessages(sessionID: home, messages: [ChatMessage(role: .user, text: "only said on this one")], sessionTitle: "Home")
        try b.saveTasks([CantripHomeTask(title: "Its own task", prompt: "x", schedule: CantripHomeSchedule(kind: .once, summary: "Once", timeZone: "UTC"))])
        try write("its own note", mine.appendingPathComponent("own.md"))
        try write("[2]", myLists.appendingPathComponent("rules.json"))
        let myTab = UUID()
        var records = UpcomingRecords()
        records.steps = [ScheduledStep(title: "A tab's step", message: "go on", tabID: myTab, runAt: Date(timeIntervalSince1970: 9e9)), ScheduledStep(title: "Home's old step", message: "x", tabID: home, runAt: Date(timeIntervalSince1970: 9e9))]
        try UpcomingStore(url: myLists.appendingPathComponent("upcoming.json")).save(records)
        let folder = c.host.folder.appendingPathComponent("home-opening")
        for round in 1...2 { // Cut off in the middle, it starts over: the second time must change nothing.
            try HomeCopyOpening.stage(try copy(from), c.host, memory: mine, in: folder)
            try HomeCopyOpening.merge(folder, into: b, open: [], name: "Desk B", aside: aside)
            try HomeCopyOpening.files(folder, home: myLists, aside: aside.appendingPathComponent("files"))
            XCTAssertEqual(try said(b, home), ["periwinkle", long, "heliotrope"], "round \(round)")
        }
        XCTAssertEqual(try said(b, tab), ["a project's tab"])
        XCTAssertEqual(try b.loadTasks().map(\.title), ["Water the plants"])
        XCTAssertEqual(text(mine.appendingPathComponent("MEMORY.md")), "The boat is called Marigold.")
        XCTAssertEqual(text(mine.appendingPathComponent("notes/keys.md")), "The spare key is under the anvil.")
        XCTAssertNil(text(mine.appendingPathComponent("notes/gone.md")), "a removed note stays removed")
        XCTAssertEqual(text(myLists.appendingPathComponent("rules.json")), "[1]")
        XCTAssertNil(text(myLists.appendingPathComponent("firewall-allowlist.json")), "what isn't copied")
        XCTAssertEqual(UpcomingStore(url: myLists.appendingPathComponent("upcoming.json")).load().steps.map(\.title), ["A tab's step"])
        // What only this device had: its messages in a conversation of their own, once; the rest beside.
        var kept: [String] = []
        try b.database.query("SELECT s.title FROM messages m JOIN sessions s ON s.id = m.session_id WHERE m.text = 'only said on this one'") { kept.append(StateDatabase.columnText($0, 0)) }
        XCTAssertEqual(kept.count, 1)
        XCTAssertTrue(kept.first?.hasPrefix("Home on Desk B until") == true, "\(kept)")
        XCTAssertTrue(text(aside.appendingPathComponent("lists.json"))?.contains("Its own task") == true || text(aside.appendingPathComponent("lists.json"))?.contains("Water the plants") == true)
        XCTAssertEqual(text(aside.appendingPathComponent("files/home/rules.json")), "[2]")
        XCTAssertTrue((fm.enumerator(at: c.host.folder.appendingPathComponent("home-before"), includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? []).contains { $0.lastPathComponent == "own.md" })
    }

    func testAConversationThatIsNewerHereStays() throws {
        let a = try store("a-state"), b = try store("b-state"), tab = UUID(), open = UUID()
        for s in [tab, open] { try a.saveMessages(sessionID: s, messages: [ChatMessage(role: .user, text: "older")], sessionTitle: "Tab", now: Date(timeIntervalSince1970: 1_000)) }
        let from = source(a)
        try from.pump(.all)
        try b.saveMessages(sessionID: tab, messages: [ChatMessage(role: .user, text: "newer")], sessionTitle: "Tab")
        let folder = c.host.folder.appendingPathComponent("home-opening")
        try HomeCopyOpening.stage(try copy(from), c.host, memory: c.dir.appendingPathComponent("b-memory"), in: folder)
        try HomeCopyOpening.merge(folder, into: b, open: [open], name: "Desk B", aside: c.dir.appendingPathComponent("aside"))
        XCTAssertEqual(try said(b, tab), ["newer"])
        XCTAssertEqual(try said(b, open), [], "a tab that is open here is left alone")
    }

    /// A device that left can't open what is written after it did.
    func testARemovedDeviceGetsNoFurtherKey() async throws {
        let s = try store("a-state"), from = source(s)
        try write("one", memory.appendingPathComponent("MEMORY.md"))
        try from.pump(.all)
        let old = try XCTUnwrap(from.objects.meta)
        XCTAssertEqual(old.keys.count, 2)
        try from.pump(.all)
        XCTAssertEqual(from.objects.meta?.log, old.log, "control: the same devices, the same log")
        _ = try await SettingsManifest.handle(["action": "cluster.remove.desk-b"], local: true)
        try from.pump(.all)
        let new = try XCTUnwrap(from.objects.meta)
        XCTAssertNotEqual(new.log, old.log)
        XCTAssertEqual(new.keys.count, 1)
        XCTAssertGreaterThan(new.serial, old.serial)
    }

    // MARK: The newest copy wins

    func testANewMainDeviceTakesANewerCopyAndNoForgedOne() throws {
        let s = try store("a-state"), from = source(s)
        try write("one", memory.appendingPathComponent("MEMORY.md"))
        try write("beside it", memory.appendingPathComponent("USER.md"))
        try from.pump(.all)
        let older = try copy(from)
        try write("two, longer", memory.appendingPathComponent("MEMORY.md"))
        try from.pump(.all)
        let newer = try copy(from, to: "box")
        XCTAssertTrue(try XCTUnwrap(newer.report).isNewer(than: older.report))
        XCTAssertFalse(try XCTUnwrap(older.report).isNewer(than: newer.report))

        let rescue = HomeCopyRescue(c.host, expected: ["box"])
        rescue.waitSeconds = 1_000
        XCTAssertNil(rescue.ready(), "the storage member hasn't said what it has")
        func json<T: Encodable>(_ v: T) throws -> Any { try JSONSerialization.jsonObject(with: JSONEncoder().encode(v)) }
        func body(_ meta: HomeCopy.Meta) throws -> [String: Any] { ["meta": try json(meta), "objects": try json(newer.after(0, most: .max))] }
        // It could say that a log of its own is the newest, sealed to this device: nobody trusts its word for it.
        XCTAssertTrue(rescue.wants("box", .init(log: "forged", epoch: 99, serial: 1, n: 50, whole: true)))
        let boxKey = ClusterCrypto.generateDeviceKey()
        var forged = try XCTUnwrap(newer.meta)
        (forged.log, forged.epoch) = ("forged", 99)
        forged.signature = ClusterCrypto.sign(forged.text, secretKey: boxKey.secretKey)
        XCTAssertThrowsError(try rescue.take("box", [], body(forged))) { XCTAssertEqual(($0 as? ClusterError)?.status, 403) }
        XCTAssertThrowsError(try rescue.take("somebody", [], body(try XCTUnwrap(newer.meta)))) { XCTAssertEqual(($0 as? ClusterError)?.code, "not-wanted") }

        XCTAssertFalse(rescue.wants("box", newer.report), "not asked again")

        // One that says it is newer and doesn't open, or lacks a part, costs this device its own copy? No.
        let own = HomeCopyObjects(HomeCopyReceiver.folder(c.host)).report
        for (name, change) in [("junk", { (all: inout [HomeCopy.Record]) in all.append(.init(n: 900, size: 4, hash: HomeCopy.hash(Data(count: 4)), drops: [])) }),
                               ("gap", { (all: inout [HomeCopy.Record]) in all.removeFirst() })] as [(String, (inout [HomeCopy.Record]) -> Void)] {
            XCTAssertTrue(rescue.wants(name, newer.report))
            var all = newer.after(0, most: .max)
            change(&all)
            let start: [String: Any] = ["meta": try json(try XCTUnwrap(newer.meta)), "objects": try json(all)]
            for n in try XCTUnwrap(try rescue.take(name, [], start)["missing"] as? [Int]) {
                let data = try newer.records[n] == nil ? Data(count: 4) : newer.read(n, 0).data
                _ = try rescue.take(name, ["\(n)", "0"], ["data": data.base64EncodedString(), "end": true])
            }
            XCTAssertThrowsError(try rescue.take(name, [], start), name) { XCTAssertEqual(($0 as? ClusterError)?.code, "damaged") }
            XCTAssertFalse(rescue.wants(name, newer.report), "not asked again")
            XCTAssertEqual(HomeCopyObjects(HomeCopyReceiver.folder(c.host)).report, own, "its own is still there")
        }

        XCTAssertFalse(rescue.wants("desk-b", older.report), "no newer than its own")
        XCTAssertTrue(rescue.wants("desk-b", newer.report))
        XCTAssertNil(rescue.ready(), "not before it is here")
        let start = try body(try XCTUnwrap(newer.meta)), missing = try XCTUnwrap(try rescue.take("desk-b", [], start)["missing"] as? [Int])
        XCTAssertFalse(missing.isEmpty)
        XCTAssertThrowsError(try rescue.take("desk-b", ["\(missing[0])", "0"], ["data": Data(count: 4).base64EncodedString(), "end": true]), "a changed part")
        for n in missing {
            let part = try newer.read(n, 0)
            _ = try rescue.take("desk-b", ["\(n)", "0"], ["data": part.data.base64EncodedString(), "end": part.end])
        }
        XCTAssertEqual(try rescue.take("desk-b", [], start)["missing"] as? [Int], [])
        XCTAssertEqual(try XCTUnwrap(rescue.ready()).report, newer.report)
        let there = c.dir.appendingPathComponent("b-memory")
        try HomeCopyOpening.stage(try XCTUnwrap(rescue.ready()), c.host, memory: there, in: c.dir.appendingPathComponent("open"))
        XCTAssertEqual(text(there.appendingPathComponent("MEMORY.md")), "two, longer")
    }

    // MARK: The memory

    func testAnotherTabsExchangeIsWrittenOnce() throws {
        let json: [String: Any] = ["id": "x1", "day": "2026-01-02", "entry": "\n## said elsewhere\n"]
        for _ in 1...2 { try HomeCopyExchanges.add(json, to: memory, c.host) }
        XCTAssertEqual(text(memory.appendingPathComponent("sessions/2026-01-02.md")), "\n## said elsewhere\n", "asked again after a lost answer")
        XCTAssertThrowsError(try HomeCopyExchanges.add(["id": "x2", "day": "../../x", "entry": "y"], to: memory, c.host))
    }

    // MARK: One Home

    func testNoTurnOfHomeBeginsWhileAnotherDeviceHasIt() {
        let tab = ChatSession(id: home), project = ChatSession(), before = tab.messages.count
        defer { HomeRole.set(away: nil, opening: nil); _ = HomeRole.takeHeld() }
        XCTAssertFalse(tab.isHomeElsewhere)
        XCTAssertFalse(HomeRole.isHolding)
        for (away, opening) in [("Desk B", nil), (nil, "Desk A")] as [(String?, String?)] {
            HomeRole.set(away: away, opening: opening)
            tab.send("hello")
            tab.drainQueue()
            XCTAssertFalse(tab.isStreaming)
            XCTAssertEqual(tab.messages.count, before)
            XCTAssertFalse(project.isHomeElsewhere, "any other tab goes on")
            XCTAssertTrue(HomeRole.takeHeld(), "it is known that something waits")
        }
    }

    // MARK: Private tool servers

    func testPrivateServersAreSharedOnlyByTheOwnersWordAndSomeNever() throws {
        let k = try XCTUnwrap(c.host.openKernel()), gate = ClusterSettings.bundles.policy.current()
        func why(_ name: String) -> String? { ClusterTools.withheld(MCPServer(name: name, command: "x"), policy: gate, shared: k.sharedPrivateServers) }
        for name in ["personal", "homelab", "bitwarden", "forms"] { XCTAssertNotNil(why(name), "\(name), before") }
        try k.setSharedPrivateServers(["Personal", "homelab"])
        XCTAssertEqual(k.sharedPrivateServers, ["homelab", "personal"])
        for name in ["personal", "homelab"] { XCTAssertNil(why(name), name) }
        for name in ["bitwarden", "forms"] {
            XCTAssertNotNil(why(name), name)
            XCTAssertThrowsError(try k.setSharedPrivateServers(["personal", name])) { XCTAssertEqual(($0 as? ClusterError)?.code, "never-shared") }
        }
        // Even if the list said so, or the Privacy Gate forgot them.
        var open = gate
        open.privacyGate.cloudRuns.excludeMCP = []
        for name in ["bitwarden", "forms"] { XCTAssertNotNil(ClusterTools.withheld(MCPServer(name: name, command: "x"), policy: open, shared: [name]), name) }
        XCTAssertEqual(k.sharedPrivateServers, ["homelab", "personal"], "a refused change changes nothing")
        try k.setSharedPrivateServers([])
        XCTAssertNotNil(why("personal"))
    }
}
