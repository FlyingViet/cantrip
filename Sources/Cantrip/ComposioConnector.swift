import Foundation

/// Composio v3.1: a short-lived managed sign-in session, then raw toolkit schemas
/// and direct execution. No session MCP URL or connection-management tools reach the model.
nonisolated struct ComposioConnector {
    typealias Transport = (URLRequest) async throws -> (Data, URLResponse)
    private typealias Object = [String: Any]
    private static let endpoint = "https://backend.composio.dev"
    private static let projectKey = "composio/project-key"
    private let secrets: MCPSecrets.Store
    private let transport: Transport

    init(secrets: MCPSecrets.Store = .keychain, transport: @escaping Transport = { try await session.data(for: $0) }) {
        self.secrets = secrets
        self.transport = transport
    }

    var configured: Bool { (try? key()) != nil }

    func configure(_ key: String) throws {
        let value = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return try secrets.delete(Self.projectKey) }
        guard value.utf8.allSatisfy({ (33...126).contains($0) }) else { throw Failure("Invalid Composio project key.") }
        try secrets.set(value, for: Self.projectKey)
    }

    private func key() throws -> String {
        guard let key = try secrets.string(Self.projectKey), !key.isEmpty else {
            throw Failure("Set a Composio project key before using this connector.")
        }
        return key
    }

    func catalog() async throws -> [ConnectorListing] {
        let key = try key()
        let items = try await pages("toolkits", key: key, filters: ["type": "native", "include_deprecated": "false"])
        var seen = Set<String>()
        return items.compactMap { item in
            guard let slug = managedToolkit(item), let name = item["name"] as? String, !name.isEmpty,
                  seen.insert(slug).inserted else { return nil }
            let meta = item["meta"] as? Object
            let category = (meta?["categories"] as? [Object])?.first?["name"] as? String
            let summary = meta?["description"] as? String ?? ""
            guard ![name, summary, category ?? "", slug].contains(where: { $0.contains(key) }) else { return nil }
            return ConnectorListing(id: "composio:" + slug, provider: "composio", title: String(name.prefix(64)),
                                    summary: String(summary.prefix(160)), category: String((category ?? "Composio").prefix(64)),
                                    symbol: "link", endpoint: Self.endpoint)
        }
    }

    private func managedToolkit(_ item: Object) -> String? {
        guard item["type"] as? String == "native", item["toolkit_type"] as? String == "api",
              item["no_auth"] as? Bool != true,
              (item["composio_managed_auth_schemes"] as? [String])?.contains("OAUTH2") == true,
              let slug = item["slug"] as? String, validToolkit(slug) else { return nil }
        return slug
    }

    private func validToolkit(_ slug: String) -> Bool {
        slug.range(of: #"^[a-z0-9][a-z0-9_-]{0,99}\z"#, options: .regularExpression) != nil
            && !slug.hasPrefix("composio")
    }

    private func toolkit(_ listing: ConnectorListing) throws -> String {
        let slug = String(listing.id.dropFirst("composio:".count))
        guard listing.provider == "composio", listing.endpoint == Self.endpoint,
              listing.id.hasPrefix("composio:"), validToolkit(slug) else { throw Failure.scope }
        return slug
    }

    private struct Binding: Codable, Equatable {
        let user: String
        let account: String
        let toolkit: String
    }

    private func binding(_ server: String) throws -> Binding? {
        guard let data = try secrets.read("\(server)/composio") else { return nil }
        guard let value = try? JSONDecoder().decode(Binding.self, from: data),
              UUID(uuidString: value.user) != nil, validToolkit(value.toolkit),
              validID(value.account, prefix: "ca_") else { throw Failure.scope }
        return value
    }

    private func validID(_ value: String, prefix: String) -> Bool {
        value.hasPrefix(prefix) && value.count > prefix.count
            && value.range(of: #"^[a-zA-Z0-9_-]{1,200}\z"#, options: .regularExpression) != nil
    }

    func connected(server: String) throws -> Bool { try binding(server) != nil }

    func connect(server: String, listing: ConnectorListing, open: @escaping @MainActor (URL) -> Void) async throws {
        guard try !connected(server: server) else { throw Failure("Disconnect this Composio account before replacing it.") }
        let slug = try toolkit(listing), key = try key()
        let details = try await request("toolkits/\(slug)", key: key)
        guard managedToolkit(details) == slug, details["enabled"] as? Bool == true else {
            throw Failure("This toolkit does not support managed Composio OAuth.")
        }

        let user = UUID().uuidString
        let session = try await request("tool_router/session", key: key, method: "POST", body: [
            "user_id": user, "toolkits": ["enable": [slug]], "manage_connections": ["enable": false],
            "workbench": ["enable": false], "proxy_execute": ["enable": false],
            "search": ["enable": false], "execute": ["enable_multi_execute": false]
        ])
        guard let id = session["session_id"] as? String, validID(id, prefix: "trs_") else { throw Failure.response }
        let path = "tool_router/session/\(id)"
        do {
            let link = try await request("\(path)/link", key: key, method: "POST", body: ["toolkit": slug])
            guard isPrivate(link), let account = link["connected_account_id"] as? String, validID(account, prefix: "ca_"),
                  let redirect = link["redirect_url"] as? String, let url = URL(string: redirect),
                  url.scheme == "https", url.host == "connect.composio.dev", url.path.hasPrefix("/link/"),
                  url.user == nil, url.password == nil, url.port == nil else { throw Failure.response }
            let value = Binding(user: user, account: account, toolkit: slug)
            try Task.checkCancellation()
            await open(url)
            let deadline = ContinuousClock.now + .seconds(180)
            while true {
                let status = try await status(of: value, key: key)
                if status == "ACTIVE" { break }
                guard status == nil || status == "INITIALIZING" || status == "INITIATED" else {
                    throw Failure("Composio sign-in failed or expired.")
                }
                guard ContinuousClock.now < deadline else { throw Failure("Composio sign-in timed out.") }
                // check:allow-timer: Composio Connect Link has no local callback; poll only during explicit sign-in.
                try await Task.sleep(for: .seconds(2))
            }
            try Task.checkCancellation()
            guard try self.key() == key, try !connected(server: server) else { throw Failure.scope }
            try secrets.write("\(server)/composio", JSONEncoder().encode(value))
        } catch {
            // A cancelled URLSession task can't close its own persistent sign-in session.
            await Task { _ = try? await request(path, key: key, method: "DELETE", timeout: 5) }.value
            throw error
        }
        _ = try? await request(path, key: key, method: "DELETE", timeout: 5)
    }

    private func isPrivate(_ item: Object) -> Bool {
        guard let experimental = item["experimental"] else { return true }
        return (experimental as? Object)?["account_type"] as? String == "PRIVATE"
    }

    /// Composio is retiring the user_id response field. Require it as a filter,
    /// along with the specific private account and toolkit, even when it isn't echoed.
    private func status(of value: Binding, key: String) async throws -> String? {
        let page = try await request("connected_accounts", key: key, query: [
            "user_ids": value.user, "connected_account_ids": value.account, "toolkit_slugs": value.toolkit,
            "account_type": "PRIVATE"
        ])
        guard let items = page["items"] as? [Object] else { throw Failure.response }
        guard let item = items.first else { return nil }
        guard items.count == 1, isPrivate(item), item["id"] as? String == value.account,
              item["user_id"] == nil || item["user_id"] as? String == value.user,
              (item["toolkit"] as? Object)?["slug"] as? String == value.toolkit,
              let auth = item["auth_config"] as? Object, auth["is_composio_managed"] as? Bool == true,
              auth["auth_scheme"] as? String == "OAUTH2", let status = item["status"] as? String else {
            throw Failure.scope
        }
        if item["is_disabled"] as? Bool == true || auth["is_disabled"] as? Bool == true { return "DISABLED" }
        return status
    }

    func disconnect(server: String) async throws {
        guard let value = try binding(server) else { return }
        let key = try key()
        guard try await status(of: value, key: key) != nil else { throw Failure.scope }
        let result = try await request("connected_accounts/\(value.account)", key: key, method: "DELETE",
                                       query: ["revoke_on_delete": "true"])
        guard result["success"] as? Bool == true else { throw Failure("Composio could not disconnect this account.") }
        if try binding(server) == value { try secrets.delete("\(server)/composio") }
    }

    private func scope(_ server: String, _ listing: ConnectorListing) throws -> Binding {
        guard let value = try binding(server), try toolkit(listing) == value.toolkit else { throw Failure.scope }
        return value
    }

    private struct Tool {
        let name: String
        let version: String
        let mcp: Object
    }

    private func validName(_ name: String, toolkit: String) -> Bool {
        let blocked: Set<Substring> = ["PROXY", "WORKBENCH", "BASH", "SHELL", "CODE", "SCRIPT", "EXECUTE",
                                       "COMMAND", "INTERPRETER", "GRAPHQL", "HTTP", "META"]
        return name.hasPrefix(toolkit.uppercased() + "_")
            && name.range(of: #"^[A-Z0-9_]{1,128}\z"#, options: .regularExpression) != nil
            && blocked.isDisjoint(with: name.split(separator: "_"))
            && !name.contains("_API_REQUEST") && !name.contains("_API_CALL")
    }

    private func allowed(_ item: Object, scope: Binding, key: String, readOnly: Bool) -> Tool? {
        guard (item["toolkit"] as? Object)?["slug"] as? String == scope.toolkit,
              let name = item["slug"] as? String, validName(name, toolkit: scope.toolkit),
              item["is_deprecated"] as? Bool == false, item["no_auth"] as? Bool == false,
              let version = item["version"] as? String, !version.isEmpty,
              let schema = item["input_parameters"] as? Object, schema["type"] as? String == "object",
              let description = item["description"] as? String else { return nil }
        if readOnly {
            let verbs = PrivateLocalTools.words(String(name.dropFirst(scope.toolkit.count + 1)))
            guard verbs.isDisjoint(with: PrivateLocalTools.writeWords), !verbs.isDisjoint(with: PrivateLocalTools.readWords),
                  let tags = item["tags"] as? [String], tags.contains("readOnlyHint"),
                  Set(tags).isSubset(of: ["readOnlyHint", "idempotentHint", "important"]) else { return nil }
        }
        let mcp: Object = ["name": name, "description": description, "inputSchema": schema,
                           "annotations": ["readOnlyHint": readOnly]]
        guard modelText(mcp, scope: scope, key: key) != nil else { return nil }
        return Tool(name: name, version: version, mcp: mcp)
    }

    func tools(server: String, listing: ConnectorListing, readOnly: Bool) async throws -> [[String: Any]] {
        let value = try scope(server, listing), key = try key()
        let items = try await pages("tools", key: key, filters: ["toolkit_slug": value.toolkit, "important": "false"])
        return items.compactMap { allowed($0, scope: value, key: key, readOnly: readOnly)?.mcp }
    }

    func call(server: String, listing: ConnectorListing, readOnly: Bool, tool: String,
              arguments: [String: Any], authorized: () async -> Bool = { true }) async throws -> (text: String, isError: Bool) {
        let value = try scope(server, listing), key = try key()
        guard validName(tool, toolkit: value.toolkit) else { throw Failure.denied }
        let item = try await request("tools/\(tool)", key: key)
        guard let verified = allowed(item, scope: value, key: key, readOnly: readOnly), verified.name == tool else {
            throw Failure.denied
        }
        guard try await status(of: value, key: key) == "ACTIVE", try binding(server) == value,
              try self.key() == key, await authorized() else { throw Failure.scope }
        let reply = try await request("tools/execute/\(verified.name)", key: key, method: "POST", body: [
            "connected_account_id": value.account, "user_id": value.user,
            "version": verified.version, "arguments": arguments
        ])
        guard reply["successful"] as? Bool == true, reply["error"] == nil || reply["error"] is NSNull else {
            return ("Composio reported a tool failure. Check the result before retrying.", true)
        }
        guard let data = reply["data"] as? Object, let text = modelText(data, scope: value, key: key) else { throw Failure.response }
        return (text, false)
    }

    private func modelText(_ data: Object, scope: Binding, key: String) -> String? {
        guard let encoded = try? JSONSerialization.data(withJSONObject: data, options: [.withoutEscapingSlashes]) else { return nil }
        let text = String(decoding: encoded, as: UTF8.self)
        guard ![key, scope.account, scope.user].contains(where: text.contains),
              !text.localizedCaseInsensitiveContains("connect.composio.dev/link/") else { return nil }
        return text
    }

    private func pages(_ path: String, key: String, filters: [String: String]) async throws -> [Object] {
        var items = [Object](), cursors = Set<String>(), query = filters
        query["limit"] = "250"
        while true {
            let page = try await request(path, key: key, query: query)
            guard let rows = page["items"] as? [Object] else { throw Failure.response }
            items += rows
            guard let cursor = page["next_cursor"] as? String, !cursor.isEmpty else { return items }
            guard cursors.count < 100, cursors.insert(cursor).inserted else { throw Failure.response }
            query["cursor"] = cursor
        }
    }

    private func request(_ path: String, key: String, method: String = "GET",
                         query: [String: String] = [:], body: Object? = nil, timeout: TimeInterval = 25) async throws -> Object {
        try Task.checkCancellation()
        var components = URLComponents(string: Self.endpoint + "/api/v3.1/" + path)!
        if !query.isEmpty {
            components.queryItems = query.map { URLQueryItem(name: $0.key, value: $0.value) }
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
        }
        guard let url = components.url else { throw Failure.response }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = method
        request.setValue(key, forHTTPHeaderField: "x-api-key")
        if let body {
            guard JSONSerialization.isValidJSONObject(body), let encoded = try? JSONSerialization.data(withJSONObject: body)
            else { throw Failure("Composio requires JSON tool arguments.") }
            request.httpBody = encoded
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        }
        let data: Data, response: URLResponse
        do { (data, response) = try await transport(request) }
        catch {
            try Task.checkCancellation()
            throw Failure("Composio could not be reached. Check for side effects before retrying.")
        }
        try Task.checkCancellation()
        guard let http = response as? HTTPURLResponse else { throw Failure.response }
        guard (200..<300).contains(http.statusCode) else {
            throw Failure("Composio request failed (HTTP \(http.statusCode)).")
        }
        guard let json = (try? JSONSerialization.jsonObject(with: data)) as? Object else { throw Failure.response }
        return json
    }

    private struct Failure: LocalizedError {
        let errorDescription: String?
        init(_ message: String) { errorDescription = message }
        static let scope = Failure("Check the Composio account and toolkit connection.")
        static let response = Failure("Composio returned an invalid or unsafe response.")
        static let denied = Failure("This Composio tool is not allowed for this connection.")
    }

    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.urlCredentialStorage = nil
        config.timeoutIntervalForResource = 30
        return URLSession(configuration: config, delegate: NoRedirects(), delegateQueue: nil)
    }()
}
