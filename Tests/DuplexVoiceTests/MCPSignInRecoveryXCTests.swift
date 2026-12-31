import Foundation
import Security
import XCTest
@testable import Cantrip

/// One tool server's saved sign-in that macOS won't let this build read: Connect replaces it and
/// goes on to the consent page, other servers keep theirs, and "locked" is said only of a locked
/// keychain. Everything runs against a throwaway keychain file or an in-memory store.
@MainActor
final class MCPSignInRecoveryXCTests: XCTestCase {
    private static let service = "Cantrip MCP Test"
    private static let password = "test"
    private var folder: URL!
    private var keychainFile: SecKeychain?

    override func setUp() async throws {
        folder = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-recovery-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    }

    override func tearDown() async throws {
        if let keychainFile {
            SecKeychainDelete(keychainFile)
            SecKeychainSetUserInteractionAllowed(true)
        }
        keychainFile = nil
        try? FileManager.default.removeItem(at: folder)
    }

    // MARK: - A real keychain file

    private func makeKeychain() throws -> MCPSecrets.Keychain {
        // A prompt would hang the test and is a bug anyway: macOS answers an error instead.
        SecKeychainSetUserInteractionAllowed(false)
        let path = folder.appendingPathComponent("test.keychain").path
        XCTAssertEqual(SecKeychainCreate(path, UInt32(Self.password.utf8.count), Self.password, false, nil, &keychainFile), errSecSuccess)
        let file = try XCTUnwrap(keychainFile)
        return MCPSecrets.Keychain(service: Self.service, file: file)
    }

    /// Saves an item as another program (`/usr/bin/security`), which leaves this one off its access list.
    private func saveAsAnotherProgram(_ account: String, _ value: String) throws {
        let tool = Process()
        tool.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        tool.arguments = ["add-generic-password", "-s", Self.service, "-a", account, "-w", value,
                          folder.appendingPathComponent("test.keychain").path]
        tool.standardOutput = FileHandle.nullDevice
        tool.standardError = FileHandle.nullDevice
        try tool.run()
        tool.waitUntilExit()
        XCTAssertEqual(tool.terminationStatus, 0)
    }

    private func failure(_ body: () throws -> Void) -> MCPSecrets.Failure? {
        do { try body(); return nil } catch { return error as? MCPSecrets.Failure }
    }

    func testAnItemAnotherBuildSavedIsUnreadableNotLockedAndSavingReplacesOnlyIt() throws {
        let keychain = try makeKeychain()
        try saveAsAnotherProgram("fake/client", "old")
        try keychain.save("other/client", Data("kept".utf8))

        let refused = failure { _ = try keychain.load("fake/client") }
        XCTAssertEqual(refused, .unreadable(account: "fake/client", status: errSecAuthFailed))
        let text = refused?.localizedDescription ?? ""
        XCTAssertTrue(text.contains("fake") && text.contains("-25293") && !text.contains("is locked"), text)

        try keychain.save("fake/client", Data("new".utf8))
        XCTAssertEqual(try keychain.load("fake/client"), Data("new".utf8))
        XCTAssertEqual(try keychain.load("other/client"), Data("kept".utf8), "another server's item stays")
    }

    func testAnItemAnotherBuildSavedCanBeRemoved() throws {
        let keychain = try makeKeychain()
        try saveAsAnotherProgram("fake/oauth", "old")
        try keychain.remove("fake/oauth")
        XCTAssertNil(try keychain.load("fake/oauth"))
    }

    func testALockedKeychainSaysLockedAndLosesNothing() throws {
        let keychain = try makeKeychain()
        try keychain.save("fake/client", Data("kept".utf8))
        SecKeychainLock(keychainFile)
        XCTAssertEqual(failure { _ = try keychain.load("fake/client") }, .locked)
        XCTAssertNotNil(failure { try keychain.save("fake/client", Data("new".utf8)) })
        XCTAssertEqual(SecKeychainUnlock(keychainFile, UInt32(Self.password.utf8.count), Self.password, true), errSecSuccess)
        XCTAssertEqual(try keychain.load("fake/client"), Data("kept".utf8))
    }

    // MARK: - Connect

    /// A sign-in server that only exists here.
    private final class SignInServer: @unchecked Sendable {
        private let lock = NSLock()
        private var count = 0
        var registrations: Int { lock.withLock { count } }

        func answer(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            let url = request.url!
            let object: [String: Any]
            switch url.path {
            case let path where path.contains("oauth-protected-resource"):
                object = ["resource": "https://tools.example.com/mcp", "authorization_servers": ["https://auth.example.com"]]
            case let path where path.contains("oauth-authorization-server") || path.contains("openid-configuration"):
                object = ["issuer": "https://auth.example.com", "authorization_endpoint": "https://auth.example.com/authorize",
                          "token_endpoint": "https://auth.example.com/token", "registration_endpoint": "https://auth.example.com/register",
                          "code_challenge_methods_supported": ["S256"]]
            case "/register":
                object = ["client_id": "client-\(lock.withLock { count += 1; return count })"]
            case "/token":
                object = ["access_token": "access", "refresh_token": "refresh", "expires_in": 3600]
            default:
                return (Data(), HTTPURLResponse(url: url, statusCode: 401, httpVersion: nil, headerFields: nil)!)
            }
            return (try JSONSerialization.data(withJSONObject: object),
                    HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!)
        }
    }

    private func makeHub(_ secrets: MCPSecrets.Store, _ server: SignInServer, consent: @escaping (URL) -> Void) -> MCPServerHub {
        let hub = MCPServerHub(signIns: MCPSignIns(secrets: secrets, transport: { try server.answer($0) }),
                               snapshot: .init(servers: [
                                   MCPServer(name: "fake", url: "https://tools.example.com/mcp", oauth: true),
                                   MCPServer(name: "other", url: "https://other.example.com/mcp", oauth: true),
                               ], importedAt: Date()))
        hub.discoveryTransport = { try server.answer($0) }
        hub.accessProbe = { _, _ in .oauth }
        hub.chrome = AgentChrome(port: 1)
        hub.openInDefaultBrowser = consent
        return hub
    }

    /// Follows the consent page's redirect, as the browser does after Approve.
    private static func approve(_ page: URL) {
        let items = URLComponents(url: page, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String { items.first { $0.name == name }?.value ?? "" }
        guard let back = URL(string: "\(value("redirect_uri"))?code=c1&state=\(value("state"))") else { return }
        URLSession.shared.dataTask(with: back).resume()
    }

    func testConnectReachesTheConsentPageWhenOneServersSavedItemIsUnreadable() async throws {
        let keychain = try makeKeychain()
        try saveAsAnotherProgram("fake/client", "old")
        try saveAsAnotherProgram("fake/oauth", "old")
        try keychain.save("other/client", Data("kept".utf8))
        let server = SignInServer()
        var pages: [URL] = []
        let hub = makeHub(.init(keychain), server) { pages.append($0); Self.approve($0) }

        hub.connect("fake")
        await hub.waitForSignIn("fake")

        XCTAssertEqual(pages.count, 1, "the consent page opened: \(String(describing: hub.states["fake"]))")
        XCTAssertTrue(pages.first?.query?.contains("client_id=client-1") == true, "with the new registration")
        XCTAssertEqual(hub.states["fake"]?.phase, .ready, hub.states["fake"]?.message ?? "")
        XCTAssertNotNil(try keychain.load("fake/client"), "the new registration can be read")
        XCTAssertNotNil(try keychain.load("fake/oauth"), "and so can the new sign-in")
        XCTAssertEqual(try keychain.load("other/client"), Data("kept".utf8), "another server's item stays")
    }

    func testConnectWithALockedKeychainSaysLockedAndChangesNothing() async throws {
        let server = SignInServer()
        var store = MCPSecrets.Store.memory()
        store.read = { _ in throw MCPSecrets.Failure.locked }
        store.write = { account, _ in XCTFail("wrote \(account)") }
        store.delete = { XCTFail("deleted \($0)") }
        let hub = makeHub(store, server) { _ in XCTFail("no consent page") }

        hub.connect("fake")
        await hub.waitForSignIn("fake")

        XCTAssertEqual(hub.states["fake"]?.phase, .locked)
        XCTAssertEqual(server.registrations, 0)
    }

    func testAnUnreadableSignInAsksForConnectInsteadOfSayingLocked() async {
        var store = MCPSecrets.Store.memory()
        store.read = { throw MCPSecrets.Failure.unreadable(account: $0, status: errSecAuthFailed) }
        let hub = makeHub(store, SignInServer()) { _ in }
        await hub.refreshStates()
        XCTAssertEqual(hub.states["fake"]?.phase, .needsSignIn)
        XCTAssertTrue(hub.states["fake"]?.message?.contains("couldn't be read (keychain error -25293)") == true)
    }
}
