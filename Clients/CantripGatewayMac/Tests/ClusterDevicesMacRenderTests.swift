import AppKit
import SwiftUI
import XCTest
@testable import Hermes

/// Settings › Devices on the Mac against a real throwaway cluster (`windows/tests/clusterDemoHost.ts`): this
/// Mac's key is enrolled and trusted, the request becomes approvable, and the page and the sheet draw. It stops
/// there, because signing asks for this Mac's Touch ID or password, which needs a person. Set
/// `TEST_RUNNER_CANTRIP_CLUSTER_DEMO` to the demo host's JSON file; the PNGs go to
/// `TEST_RUNNER_CANTRIP_CLUSTER_SHOTS`.
@MainActor
final class ClusterDevicesMacRenderTests: XCTestCase {
    private final class Box { var values: [String: String] = [:] }

    func testEnrolsThisMacAndDrawsTheApproval() async throws {
        let environment = ProcessInfo.processInfo.environment
        guard let file = environment["CANTRIP_CLUSTER_DEMO"], let folder = environment["CANTRIP_CLUSTER_SHOTS"] else {
            throw XCTSkip("Start windows/tests/clusterDemoHost.ts and set CANTRIP_CLUSTER_DEMO and CANTRIP_CLUSTER_SHOTS")
        }
        let demo = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(contentsOf: URL(fileURLWithPath: file))) as? [String: Any])
        func control(_ route: String) async throws -> Any {
            let url = try XCTUnwrap(URL(string: "http://127.0.0.1:\(demo["control"]!)/\(route)"))
            return try JSONSerialization.jsonObject(with: try await URLSession.shared.data(from: url).0)
        }
        let answer = try await control("again")
        let request = try XCTUnwrap(answer as? [String: String])
        let name = request["name"]!

        let box = Box()
        let memory = ServerCredentialStore(read: { box.values[$0] }, write: { box.values[$0] = $1 }, remove: { box.values[$0] = nil })
        let defaults = try XCTUnwrap(UserDefaults(suiteName: UUID().uuidString))
        // Saved before the model exists, so it never looks for a Mac paired by an earlier run.
        let macs = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: memory)
        try macs.add(ServerDraft(name: "desk-a", url: "http://127.0.0.1:\(demo["port"]!)", credential: demo["token"] as! String, tailscaleOnly: true))
        let remote = CantripRemoteModel(servers: macs)
        try await remote.selectServer(try XCTUnwrap(macs.servers.first))
        let env = HermesEnv(servers: ServerProfiles(kind: .hermes, defaults: defaults, credentials: memory), defaults: defaults)
        let store = CantripSettingsStore(approvalKey: ClusterApprovalKey(read: { box.values["key"] }, write: { box.values["key"] = $0 }, authorize: { _ in }))
        store.attach(remote)
        await store.load()

        func pending(_ action: String) throws -> CantripSettingsStore.PendingApproval {
            let field = try XCTUnwrap(store.manifest?.field(action), action)
            return .init(field: field, signed: try XCTUnwrap(field.signed))
        }
        let enrollError = await store.approve(try pending(CantripSettingsManifest.enrollKey), code: "")
        XCTAssertNil(enrollError)
        let trusted = try await control("trust")
        XCTAssertEqual(trusted as? [Int], [200])
        await store.load(force: true)
        let fields = store.manifest?.pages.flatMap { $0.sections.flatMap(\.fields) } ?? []
        let join = try pending(try XCTUnwrap(fields.first { $0.signed?.kind == "join" && $0.signed?.name == name }?.key))
        XCTAssertFalse(join.field.isReadOnly, "this Mac may approve now")
        let page = NavigationStack { SettingsDevicesPage(env: env, remote: remote).formStyle(.grouped) }.environment(\.cantripSettings, store)
        try save(page, size: NSSize(width: 760, height: 900), to: folder, "mac-devices")
        try save(ClusterApprovalSheet(store: store, pending: join), size: NSSize(width: 480, height: 620), to: folder, "mac-approve")
    }

    private func save(_ view: some View, size: NSSize, to folder: String, _ name: String) throws {
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.contentViewController = NSHostingController(rootView: view.preferredColorScheme(.dark))
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(size)
        window.isReleasedWhenClosed = false
        window.makeKeyAndOrderFront(nil)
        defer { window.close() }
        RunLoop.main.run(until: Date().addingTimeInterval(0.8))
        let root = try XCTUnwrap(window.contentView), rep = try XCTUnwrap(root.bitmapImageRepForCachingDisplay(in: root.bounds))
        root.cacheDisplay(in: root.bounds, to: rep)
        try XCTUnwrap(rep.representation(using: .png, properties: [:])).write(to: URL(fileURLWithPath: folder).appendingPathComponent("\(name).png"))
    }
}
