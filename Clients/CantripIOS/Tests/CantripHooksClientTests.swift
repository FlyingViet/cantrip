import XCTest
@testable import Hermes

private final class HooksTestURLProtocol: URLProtocol {
    static var handler: ((URLRequest) throws -> (Int, Data))?
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        do {
            let (status, body) = try handler(request)
            let response = HTTPURLResponse(
                url: request.url!,
                statusCode: status,
                httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": "application/json"]
            )!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: body)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}

@MainActor
final class CantripHooksClientTests: XCTestCase {
    override func tearDown() {
        HooksTestURLProtocol.handler = nil
        super.tearDown()
    }

    private func makeModel() async throws -> (CantripRemoteModel, URLSession) {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HooksTestURLProtocol.self]
        let client = URLSession(configuration: config)
        let suite = "CantripHooksClientTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        addTeardownBlock { defaults.removePersistentDomain(forName: suite) }
        var secrets: [String: String] = [:]
        let credentials = ServerCredentialStore(
            read: { secrets[$0] },
            write: { secrets[$0] = $1 },
            remove: { secrets[$0] = nil }
        )
        let servers = ServerProfiles(kind: .cantrip, defaults: defaults, credentials: credentials)
        let model = CantripRemoteModel(
            urlSession: client,
            servers: servers,
            savedCopy: CantripSavedCopy(directory: nil),
            outboxStore: CantripOutboxStore(directory: nil),
            networkMonitor: CantripNetworkMonitor(startMonitoring: false)
        )
        let ok = await model.configure(
            url: "https://cantrip.example",
            pairingToken: "hooks-token",
            tailscaleOnly: true,
            startPollingImmediately: false
        )
        XCTAssertTrue(ok)
        return (model, client)
    }

    func testHooksSnapshotFetchToggleTrustAndTestRoundTrip() async throws {
        let (model, client) = try await makeModel()
        defer { client.invalidateAndCancel() }

        var hookEnabled = true
        var trusted = false
        let sha = String(repeating: "a", count: 64)

        func payload(includeTest: Bool = false) -> Data {
            var obj: [String: Any] = [
                "revision": hookEnabled ? "rev1" : "rev2",
                "enabled": true,
                "file": "~/Library/Application Support/Cantrip/hooks.json",
                "hooks": [[
                    "hookID": "pre-push-gate",
                    "name": "Pre-Push Gate",
                    "description": "Verify release launch stamp",
                    "enabled": hookEnabled,
                    "scope": "global",
                    "events": ["PreToolUse"],
                    "action": "command",
                    "onError": "failClosed",
                    "timeoutSeconds": 15,
                    "async": false,
                    "summary": "cmd: git push · pre-push.sh",
                ]],
                "trustedRepos": trusted ? [[
                    "repoPath": "/tmp/demo-repo",
                    "approvedSHA256": sha,
                    "hookCount": 1,
                    "approvedAt": "2026-12-10T10:00:00Z",
                    "approvedBy": "Remote",
                    "disabledHookIDs": [],
                ]] : [],
                "pendingRepoTrusts": trusted ? [] : [[
                    "repoPath": "/tmp/demo-repo",
                    "repoName": "demo-repo",
                    "currentSHA256": sha,
                    "hookIDs": ["repo-gate"],
                    "hookSummaries": ["repo-gate (PreMerge · command)"],
                    "reason": "Not yet approved",
                    "discoveredAt": "2026-12-10T09:59:00Z",
                ]],
                "logs": [[
                    "id": "11111111-1111-1111-1111-111111111111",
                    "timestamp": "2026-12-10T10:00:00Z",
                    "hookID": "pre-push-gate",
                    "hookName": "Pre-Push Gate",
                    "scope": "global",
                    "event": "PreToolUse",
                    "backend": "copilot",
                    "tabID": "host",
                    "tabKind": "regular",
                    "project": "demo-repo",
                    "tool": "shell",
                    "outcome": "pass",
                    "durationMs": 14,
                ]],
            ]
            if includeTest {
                obj["testResult"] = [
                    "hookID": "pre-push-gate",
                    "hookName": "Pre-Push Gate",
                    "scope": "global",
                    "event": "PreToolUse",
                    "matched": true,
                    "outcome": "pass",
                    "decision": "allow",
                    "durationMs": 9,
                ]
            }
            return try! JSONSerialization.data(withJSONObject: obj)
        }

        HooksTestURLProtocol.handler = { request in
            XCTAssertEqual(request.url?.path, "/api/v1/hooks")
            if request.httpMethod == "GET" {
                return (200, payload())
            }
            var bodyData = request.httpBody ?? Data()
            if bodyData.isEmpty, let stream = request.httpBodyStream {
                stream.open()
                defer { stream.close() }
                var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable {
                    let n = stream.read(&buf, maxLength: buf.count)
                    if n <= 0 { break }
                    bodyData.append(buf, count: n)
                }
            }
            let json = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
            if let toggle = json["setHookEnabled"] as? [String: Any], let en = toggle["enabled"] as? Bool {
                hookEnabled = en
                return (200, payload())
            }
            if json["trustRepo"] != nil {
                trusted = true
                return (200, payload())
            }
            if json["testHook"] != nil {
                return (200, payload(includeTest: true))
            }
            return (400, Data(#"{"error":"unexpected"}"#.utf8))
        }

        let snap = try await model.hooks()
        XCTAssertTrue(snap.enabled)
        XCTAssertEqual(snap.hooks.count, 1)
        XCTAssertEqual(snap.pendingRepoTrusts.count, 1)
        XCTAssertEqual(snap.logs.first?.durationMs, 14)

        let toggled = try await model.updateHooks(["setHookEnabled": ["id": "pre-push-gate", "enabled": false]])
        XCTAssertEqual(toggled.hooks.first?.enabled, false)

        let approved = try await model.updateHooks(["trustRepo": ["repoPath": "/tmp/demo-repo", "sha256": sha]])
        XCTAssertTrue(approved.pendingRepoTrusts.isEmpty)
        XCTAssertEqual(approved.trustedRepos.count, 1)

        let tested = try await model.updateHooks(["testHook": ["id": "pre-push-gate", "event": "PreToolUse"]])
        XCTAssertEqual(tested.testResult?.outcome, "pass")
    }
}
