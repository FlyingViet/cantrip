import Foundation
import XCTest
@testable import Cantrip

final class ComposioConnectorXCTests: XCTestCase {
    private typealias Object = [String: Any]
    private let server = "connector_\(UUID().uuidString)"
    private let listing = ConnectorListing(id: "composio:gmail", provider: "composio", title: "Gmail", summary: "",
                                           category: "Email", symbol: "link", endpoint: "https://backend.composio.dev")

    private final class Provider {
        let store = MCPSecrets.Store.memory()
        var users = [String]()
        var executed = [Object]()
        var revoked = [String]()
        var requests = [URLRequest]()
        var accountOverride: Object = [:]
        var consentHost = "connect.composio.dev"
        var result: Object = ["successful": true, "data": ["count": 3], "error": NSNull(), "log_id": "not-for-models"]
        var failExecution = false
        let gmail: Object = ["slug": "gmail", "name": "Gmail", "type": "native", "toolkit_type": "api",
                             "enabled": true, "composio_managed_auth_schemes": ["OAUTH2"]]
        var tools: [Object] = [
            ("GMAIL_FETCH_EMAILS", ["readOnlyHint", "idempotentHint"]),
            ("GMAIL_SEND_EMAIL", ["createHint"]),
            ("GMAIL_DELETE_MESSAGE", ["readOnlyHint"]),
            ("GMAIL_GET_AND_REMOVE", ["readOnlyHint"]),
            ("GMAIL_GET_LABELS", []),
            ("GMAIL_LIST_DRAFTS", ["readOnlyHint", "updateHint"]),
            ("GMAIL_RUN_CODE", ["readOnlyHint"]),
            ("GMAIL_PROXY_REQUEST", ["readOnlyHint"]),
            ("COMPOSIO_SEARCH_TOOLS", ["readOnlyHint"]),
            ("GMAIL_OTHER_ACCOUNT", ["readOnlyHint"])
        ].map { name, tags in
            ["slug": name, "description": name, "version": "20261201_00", "is_deprecated": false,
             "toolkit": ["slug": name == "GMAIL_OTHER_ACCOUNT" ? "calendar" : "gmail"],
             "tags": tags, "no_auth": false, "input_parameters": ["type": "object", "properties": [:]]]
        }

        func client() throws -> ComposioConnector {
            let client = ComposioConnector(secrets: store, transport: send)
            try client.configure("  fixture-project-key \n")
            return client
        }

        func send(_ request: URLRequest) async throws -> (Data, URLResponse) {
            requests.append(request)
            let url = try XCTUnwrap(request.url)
            XCTAssertEqual(url.scheme, "https")
            XCTAssertEqual(url.host, "backend.composio.dev")
            XCTAssertEqual(request.value(forHTTPHeaderField: "x-api-key"), "fixture-project-key")
            let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
            let query = Dictionary(uniqueKeysWithValues: items.map { ($0.name, $0.value ?? "") })
            let body = try request.httpBody.map { try XCTUnwrap(JSONSerialization.jsonObject(with: $0) as? Object) } ?? [:]
            var code = 200
            let response: Object
            switch "\(request.httpMethod ?? "") \(url.path)" {
            case "GET /api/v3.1/toolkits":
                XCTAssertEqual(query["type"], "native")
                if let cursor = query["cursor"] {
                    XCTAssertEqual(cursor, "page+2=")
                    response = ["items": [gmail], "next_cursor": NSNull()]
                } else {
                    response = ["items": [gmail.merging(["composio_managed_auth_schemes": ["API_KEY"]]) { _, new in new },
                                          gmail.merging(["type": "custom"]) { _, new in new }], "next_cursor": "page+2="]
                }
            case "GET /api/v3.1/toolkits/gmail":
                response = gmail
            case "POST /api/v3.1/tool_router/session":
                XCTAssertEqual(body["toolkits"] as? [String: [String]], ["enable": ["gmail"]])
                for field in ["manage_connections", "workbench", "proxy_execute"] {
                    XCTAssertEqual(body[field] as? [String: Bool], ["enable": false])
                }
                users.append(try XCTUnwrap(body["user_id"] as? String))
                response = ["session_id": "trs_\(users.count)"]
                code = 201
            case "POST /api/v3.1/tool_router/session/trs_\(users.count)/link":
                XCTAssertEqual(body as? [String: String], ["toolkit": "gmail"])
                response = ["connected_account_id": "ca_\(users.count)", "link_token": "private",
                            "redirect_url": "https://\(consentHost)/link/ln_private"]
                code = 201
            case "DELETE /api/v3.1/tool_router/session/trs_\(users.count)":
                response = ["deleted": true]
            case "GET /api/v3.1/connected_accounts":
                let index = try XCTUnwrap(users.firstIndex(of: query["user_ids"] ?? ""))
                let id = "ca_\(index + 1)"
                XCTAssertEqual(query, ["user_ids": users[index], "connected_account_ids": id,
                                       "toolkit_slugs": "gmail", "account_type": "PRIVATE"])
                let account: Object = ["id": id, "status": "ACTIVE", "toolkit": ["slug": "gmail"],
                                       "auth_config": ["is_composio_managed": true, "auth_scheme": "OAUTH2"]]
                response = ["items": [account.merging(accountOverride) { _, new in new }]]
            case "DELETE /api/v3.1/connected_accounts/ca_1":
                XCTAssertEqual(query, ["revoke_on_delete": "true"])
                revoked.append(url.lastPathComponent)
                response = ["success": true]
            case "GET /api/v3.1/tools":
                XCTAssertEqual(query["toolkit_slug"], "gmail")
                response = ["items": tools]
            case "POST /api/v3.1/tools/execute/GMAIL_FETCH_EMAILS", "POST /api/v3.1/tools/execute/GMAIL_SEND_EMAIL":
                executed.append(body)
                if failExecution { code = 503 }
                response = result
            default:
                guard request.httpMethod == "GET", url.path.hasPrefix("/api/v3.1/tools/"),
                      let tool = tools.first(where: { $0["slug"] as? String == url.lastPathComponent }) else {
                    XCTFail("Unexpected provider request")
                    throw URLError(.badURL)
                }
                response = tool
            }
            return (try JSONSerialization.data(withJSONObject: response),
                    HTTPURLResponse(url: url, statusCode: code, httpVersion: nil, headerFields: nil)!)
        }
    }

    func testProjectKeyAndPagedManagedCatalog() async throws {
        let provider = Provider()
        let client = try provider.client()
        XCTAssertTrue(client.configured)
        let entries = try await client.catalog()
        XCTAssertEqual(entries.map(\.id), ["composio:gmail"])
        XCTAssertEqual(entries.first?.endpoint, listing.endpoint)
        XCTAssertTrue(provider.users.isEmpty)
        try client.configure(" \n ")
        XCTAssertFalse(client.configured)
        do { _ = try await client.catalog(); XCTFail("Missing key") } catch {}
        XCTAssertEqual(provider.requests.count, 2)
    }

    func testOAuthAndExecutionStayPinnedToSelectedAccount() async throws {
        let provider = Provider(), second = "connector_\(UUID().uuidString)"
        let client = try provider.client()
        for name in [server, second] {
            try await client.connect(server: name, listing: listing) { url in
                XCTAssertEqual(url.absoluteString, "https://connect.composio.dev/link/ln_private")
            }
        }
        XCTAssertEqual(Set(provider.users).count, 2)
        let restored = ComposioConnector(secrets: provider.store, transport: provider.send)
        for (index, name) in [second, server].enumerated() {
            let output = try await restored.call(server: name, listing: listing, readOnly: true, tool: "GMAIL_FETCH_EMAILS",
                                                 arguments: ["user_id": "me", "query": "unread"])
            XCTAssertFalse(output.isError)
            XCTAssertEqual(output.text, #"{"count":3}"#)
            let body = try XCTUnwrap(provider.executed.last)
            XCTAssertEqual(body["user_id"] as? String, provider.users[1 - index])
            XCTAssertEqual(body["connected_account_id"] as? String, "ca_\(2 - index)")
            XCTAssertEqual(body["version"] as? String, "20261201_00")
            XCTAssertEqual(body["arguments"] as? [String: String], ["user_id": "me", "query": "unread"])
        }
        try await restored.disconnect(server: server)
        XCTAssertEqual(provider.revoked, ["ca_1"])
        XCTAssertFalse(try restored.connected(server: server))
        XCTAssertTrue(try restored.connected(server: second))
    }

    func testNeverBindWrongAccountOrOpenUntrustedLink() async throws {
        let provider = Provider(), client = try provider.client()
        let invalid: [Object] = [["id": "ca_other"], ["status": "FAILED"], ["user_id": "other"],
                                 ["experimental": ["account_type": "SHARED"]]]
        for bad in invalid {
            provider.accountOverride = bad
            do { try await client.connect(server: server, listing: listing) { _ in }; XCTFail("Invalid account") } catch {}
            XCTAssertFalse(try client.connected(server: server))
        }
        provider.consentHost = "connect.composio.dev.example.com"
        do {
            try await client.connect(server: server, listing: listing) { _ in XCTFail("Unexpected browser navigation") }
            XCTFail("Invalid redirect")
        } catch { XCTAssertFalse(error.localizedDescription.contains("ln_private")) }
        XCTAssertFalse(try client.connected(server: server))
        XCTAssertTrue(provider.revoked.isEmpty)
    }

    func testCancelledConsentDoesNotCreateABinding() async throws {
        let provider = Provider(), client = try provider.client()
        provider.accountOverride = ["status": "INITIATED"]
        let task = Task {
            try await client.connect(server: server, listing: listing) { _ in
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do { try await task.value; XCTFail("Cancelled sign-in") } catch is CancellationError {}
        XCTAssertFalse(try client.connected(server: server))
        XCTAssertTrue(provider.requests.contains { $0.httpMethod == "DELETE" && $0.url?.lastPathComponent == "trs_1" })
    }

    func testToolListAndDirectCallBothEnforceReadOnlyAndScope() async throws {
        let provider = Provider(), client = try provider.client()
        try await client.connect(server: server, listing: listing) { _ in }
        let tools = try await client.tools(server: server, listing: listing, readOnly: true)
        XCTAssertEqual(tools.compactMap { $0["name"] as? String }, ["GMAIL_FETCH_EMAILS"])
        XCTAssertEqual((tools.first?["inputSchema"] as? Object)?["type"] as? String, "object")
        for name in ["GMAIL_SEND_EMAIL", "GMAIL_LIST_DRAFTS", "GMAIL_GET_LABELS", "COMPOSIO_SEARCH_TOOLS",
                     "GMAIL_OTHER_ACCOUNT", "GMAIL_PROXY_REQUEST", "GMAIL_RUN_CODE", "GMAIL_../proxy"] {
            do {
                _ = try await client.call(server: server, listing: listing, readOnly: true, tool: name, arguments: [:])
                XCTFail("Expected refusal")
            } catch {}
        }
        provider.accountOverride = ["user_id": "not-the-owner"]
        do {
            _ = try await client.call(server: server, listing: listing, readOnly: false, tool: "GMAIL_SEND_EMAIL", arguments: [:])
            XCTFail("Account changed")
        } catch {}
        do { try await client.disconnect(server: server); XCTFail("Account changed") } catch {}
        XCTAssertTrue(try client.connected(server: server))
        XCTAssertTrue(provider.executed.isEmpty)
        XCTAssertTrue(provider.revoked.isEmpty)
    }

    func testConsentLinksNeverReachToolSchemasOrResults() async throws {
        let provider = Provider(), client = try provider.client()
        try await client.connect(server: server, listing: listing) { _ in }
        let link = "https://connect.composio.dev/link/ln_private"
        provider.tools[0]["description"] = link
        let tools = try await client.tools(server: server, listing: listing, readOnly: true)
        XCTAssertTrue(tools.isEmpty)
        provider.tools[0]["description"] = "Read mail"
        provider.result = ["successful": true, "data": ["redirect": link]]
        do {
            _ = try await client.call(server: server, listing: listing, readOnly: true, tool: "GMAIL_FETCH_EMAILS", arguments: [:])
            XCTFail("Unsafe tool output")
        } catch { XCTAssertFalse(error.localizedDescription.contains("ln_private")) }
    }

    func testFailedWritesAreNotRetriedAndErrorsStayPrivate() async throws {
        let provider = Provider(), client = try provider.client()
        try await client.connect(server: server, listing: listing) { _ in }
        provider.result = ["successful": false, "error": "https://connect.composio.dev/link/ln_private", "data": [:]]
        let failure = try await client.call(server: server, listing: listing, readOnly: false,
                                            tool: "GMAIL_SEND_EMAIL", arguments: [:])
        XCTAssertTrue(failure.isError)
        XCTAssertFalse(failure.text.contains("ln_private"))
        provider.failExecution = true
        do {
            _ = try await client.call(server: server, listing: listing, readOnly: false, tool: "GMAIL_SEND_EMAIL", arguments: [:])
            XCTFail("Expected HTTP error")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("503"))
            XCTAssertFalse(error.localizedDescription.contains("ln_private"))
        }
        XCTAssertEqual(provider.executed.count, 2)
    }
}
