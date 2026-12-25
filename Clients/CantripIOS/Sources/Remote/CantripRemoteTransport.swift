import CryptoKit
import Foundation
import Network
import Security

enum CantripRemoteError: LocalizedError {
    case invalidURL(String)
    case missingToken
    case keychain(String)
    case authentication
    case accessAuthentication(String)
    case transport(String)
    /// Like `transport`, and the request certainly never left this device.
    case unreached(String)
    case notSent(String)
    case http(Int, String)
    case decoding
    case invalidResponse
    case imagesUnsupported
    case videosUnsupported
    case autoDeliveryUnsupported
    case queueRemovalUnsupported
    case queueSendNowUnsupported
    case queueManagementUnsupported
    case childTabsUnsupported
    case startFreshUnsupported
    case tabMetadataUnsupported
    case tabReorderingUnsupported
    case tabSectionsUnsupported
    case githubBuildsUnsupported
    case memoryUnsupported
    case maintenanceUnsupported
    case copilotUsageUnsupported
    case usageFallbackUnsupported
    case modelTiersUnsupported
    case mcpUnsupported
    case backendsUnsupported
    case skillsUnsupported
    case settingsUnsupported
    /// A `400` whose reason is shown as the Mac wrote it.
    case rejected(String)
    case modelSettingsUnsupported
    case privateLocalUnsupported

    static func isRouteFailure(_ error: Error) -> Bool {
        switch error {
        case CantripRemoteError.transport, CantripRemoteError.unreached, CantripRemoteError.invalidResponse:
            return true
        case CantripRemoteError.http(let status, _):
            return [502, 503, 504].contains(status)
        default:
            return false
        }
    }

    /// No connection was made, so the other side can't have done anything with the request.
    static func from(_ error: URLError) -> CantripRemoteError {
        switch error.code {
        case .cannotConnectToHost, .cannotFindHost, .dnsLookupFailed, .notConnectedToInternet:
            return .unreached(error.localizedDescription)
        default:
            return .transport(error.localizedDescription)
        }
    }

    var errorDescription: String? {
        switch self {
        case .invalidURL(let message):
            return message
        case .missingToken:
            return "Enter the Cantrip pairing token."
        case .keychain(let message):
            return message
        case .authentication:
            return "Cantrip rejected the pairing token. Open Remote settings and enter the current token."
        case .accessAuthentication(let message):
            return message
        case .transport(let message), .unreached(let message):
            return "Could not reach Cantrip. \(message)"
        case .notSent(let message):
            return "\(message) The request was not sent. Check the connection and try again."
        case .http(let status, let message):
            return "Cantrip returned HTTP \(status): \(message)"
        case .decoding:
            return "Cantrip returned data this app could not read. Update both apps and try again."
        case .invalidResponse:
            return "Cantrip returned an invalid HTTP response."
        case .imagesUnsupported:
            return "Image attachments require an updated Cantrip host using Claude, Copilot, or Codex. Your images have not been sent."
        case .videosUnsupported:
            return "Video analysis requires an updated Cantrip host using Claude, Copilot, or Codex. Your video has not been sent."
        case .autoDeliveryUnsupported:
            return "Update and reopen Cantrip on your Mac for Auto sending, or choose Queue, Redirect, or Inject. Your message has not been sent."
        case .queueRemovalUnsupported:
            return "Update and reopen Cantrip on your Mac to remove queued messages from Cantrip Agent."
        case .queueSendNowUnsupported:
            return "Update and reopen Cantrip on your Mac to send queued messages now from Cantrip Agent. The message is still queued."
        case .queueManagementUnsupported:
            return "Update and reopen Cantrip on your Mac to edit, merge, or reorder queued messages."
        case .childTabsUnsupported:
            return "Update and reopen Cantrip on your Mac to run queued messages in child tabs. The message is still queued."
        case .startFreshUnsupported:
            return "Update and reopen Cantrip on your Mac to start fresh. Nothing in the tab has changed."
        case .tabMetadataUnsupported:
            return "Update and reopen Cantrip on your Mac to rename or lock its tabs."
        case .tabReorderingUnsupported:
            return "Update and reopen Cantrip on your Mac to reorder its tabs."
        case .tabSectionsUnsupported:
            return "Update and reopen Cantrip on your Mac to group its tabs into sections."
        case .githubBuildsUnsupported:
            return "Update and reopen Cantrip on your Mac to view GitHub builds."
        case .memoryUnsupported:
            return "Update and reopen Cantrip on your Mac to view its saved memory."
        case .maintenanceUnsupported:
            return "Update and reopen Cantrip on the Mac once to enable remote updates and rebuilds."
        case .copilotUsageUnsupported:
            return "Update and reopen Cantrip on your Mac to view Copilot account usage."
        case .usageFallbackUnsupported:
            return "Update and reopen Cantrip on your Mac to choose a usage limit fallback."
        case .modelTiersUnsupported:
            return "Update and reopen Cantrip on your Mac to edit its model tiers."
        case .mcpUnsupported:
            return "Update and reopen Cantrip on your Mac to manage its shared MCP servers."
        case .backendsUnsupported:
            return CantripBackendText.unsupported
        case .skillsUnsupported:
            return CantripSkills.unsupported
        case .settingsUnsupported:
            return "Update and reopen Cantrip on your Mac to change its settings from here."
        case .rejected(let message):
            return message
        case .modelSettingsUnsupported:
            return "Update and reopen Cantrip on your Mac to change a tab's model, effort and context window."
        case .privateLocalUnsupported:
            return "Update and reopen Cantrip on the Mac to use the saved Private Local tab. No cloud tab will be used instead."
        }
    }
}

enum CantripRemoteCredentials {
    static let account = "cantrip.remote.pairing-token"
    static let service = "AgentGateway"

    static func loadToken() -> String? {
        #if CANTRIP_EMBEDDED
        return EmbeddedSecrets.get(account)
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var result: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &result) == errSecSuccess,
              let data = result as? Data,
              let token = String(data: data, encoding: .utf8)
        else { return nil }
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    static func saveToken(_ token: String) throws {
        #if CANTRIP_EMBEDDED
        return EmbeddedSecrets.set(token, for: account)
        #endif
        let data = Data(token.utf8)
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        let update: [String: Any] = [
            kSecValueData as String: data,
            kSecAttrAccessible as String: kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly,
        ]
        let updateStatus = SecItemUpdate(query as CFDictionary, update as CFDictionary)
        if updateStatus == errSecSuccess { return }
        guard updateStatus == errSecItemNotFound else {
            throw CantripRemoteError.keychain(
                "The pairing token could not be updated in Keychain (error \(updateStatus))."
            )
        }

        var item = query
        item.merge(update) { _, new in new }
        let addStatus = SecItemAdd(item as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            throw CantripRemoteError.keychain(
                "The pairing token could not be saved in Keychain (error \(addStatus))."
            )
        }
    }

    static func removeToken() throws {
        #if CANTRIP_EMBEDDED
        return EmbeddedSecrets.set(nil, for: account)
        #endif
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrAccount as String: account,
            kSecAttrService as String: service,
        ]
        let status = SecItemDelete(query as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else {
            throw CantripRemoteError.keychain(
                "The pairing token could not be removed from Keychain (error \(status))."
            )
        }
    }
}

actor CantripRequestGate {
    var locked = false
    var waiters: [CheckedContinuation<Void, Never>] = []

    func withLock<T>(_ operation: () async throws -> T) async throws -> T {
        await lock()
        defer { unlock() }
        try Task.checkCancellation()
        return try await operation()
    }

    func lock() async {
        if !locked {
            locked = true
            return
        }
        await withCheckedContinuation { continuation in
            waiters.append(continuation)
        }
    }

    func unlock() {
        if waiters.isEmpty {
            locked = false
        } else {
            waiters.removeFirst().resume()
        }
    }
}

enum CantripTransport: Hashable, Sendable {
    case lan(NWEndpoint)
    case remote(URL)
    case fallbackRemote(URL)

    /// True for Bonjour-discovered local Wi-Fi endpoints (`.service`), false for saved direct
    /// `.hostPort` addresses or HTTPS remotes.
    var isBonjourLAN: Bool {
        if case .lan(.service) = self { return true }
        return false
    }

    var isFallbackRemote: Bool {
        if case .fallbackRemote = self { return true }
        return false
    }

    /// Priority rank (lower is preferred):
    /// 0: Home LAN / Bonjour (`.lan(.service)`)
    /// 1: Primary Remote (`.remote`, e.g. Tailscale HTTPS)
    /// 2: Direct TLS-PSK address (`.lan(.hostPort)`)
    /// 3: Fallback Remote (`.fallbackRemote`, e.g. Cloudflare Tunnel HTTPS)
    var priorityRank: Int {
        switch self {
        case .lan(.service): return 0
        case .remote: return 1
        case .lan: return 2
        case .fallbackRemote: return 3
        }
    }
}

/// A Mac's encrypted (TLS-PSK) LAN listener saved as host:port, e.g. "203.0.113.10:8766" for
/// a Mac without Tailscale that the phone reaches through a Tailscale subnet router. It is
/// tried like a Bonjour-discovered endpoint, so it works away from home where Bonjour can't.
enum CantripDirectAddress {
    static let example = "203.0.113.10:8766"

    /// The address in canonical form, nil when empty.
    static func normalized(_ raw: String?) throws -> String? {
        let value = (raw ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !value.isEmpty else { return nil }
        guard let (host, port) = split(value) else {
            throw ServerConfigurationError(
                message: "Enter the direct address as host:port, for example \(example). Set the port in Cantrip's Remote control settings on that Mac."
            )
        }
        return host.contains(":") ? "[\(host)]:\(port)" : "\(host):\(port)"
    }

    static func endpoint(_ value: String?) -> NWEndpoint? {
        guard let value, let (host, port) = split(value),
              let nwPort = NWEndpoint.Port(rawValue: port) else { return nil }
        return .hostPort(host: NWEndpoint.Host(host), port: nwPort)
    }

    static func split(_ value: String) -> (String, UInt16)? {
        let host: Substring
        let portText: Substring
        if value.hasPrefix("[") {
            guard let close = value.firstIndex(of: "]"),
                  value[value.index(after: close)...].hasPrefix(":") else { return nil }
            host = value[value.index(after: value.startIndex)..<close]
            portText = value[value.index(close, offsetBy: 2)...]
        } else {
            let parts = value.split(separator: ":", omittingEmptySubsequences: false)
            guard parts.count == 2 else { return nil }
            host = parts[0]
            portText = parts[1]
        }
        guard !host.isEmpty, host.count <= 253,
              host.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || ".-:%".contains($0)) }),
              portText.allSatisfy(\.isNumber), let port = UInt16(portText), port > 0 else { return nil }
        return (host.lowercased(), port)
    }
}

enum CantripLANProtocol {
    static let serviceType = "_cantrip-remote._tcp"
    static let remoteIdentity = "cantrip-remote-v1"
    static let ticketIdentity = "cantrip-ticket-v1"
    /// Followed by the client's ID: a paired client of a cluster with a key of its own.
    static let clientIdentityPrefix = "cantrip-client-v1:"

    static func parameters(token: String) -> NWParameters {
        parameters(secret: token, identity: remoteIdentity)
    }

    static func parameters(proof: CantripClusterProof) -> NWParameters {
        parameters(secret: proof.lanSecret, identity: proof.lanIdentity)
    }

    /// Ephemeral TLS-PSK parameters keyed strictly by a single-use pairing ticket (`cantrip-ticket-v1`).
    static func ticketParameters(ticket: String) -> NWParameters {
        parameters(secret: ticket, identity: ticketIdentity)
    }

    private static func parameters(secret: String, identity identityString: String) -> NWParameters {
        let tls = NWProtocolTLS.Options()
        let derivedKey = Data(SHA256.hash(data: Data(secret.utf8)))
        let key = derivedKey.withUnsafeBytes { DispatchData(bytes: $0) }
        let identity = Data(identityString.utf8).withUnsafeBytes {
            DispatchData(bytes: $0)
        }
        sec_protocol_options_add_pre_shared_key(
            tls.securityProtocolOptions,
            key as dispatch_data_t,
            identity as dispatch_data_t
        )
        sec_protocol_options_set_min_tls_protocol_version(
            tls.securityProtocolOptions,
            .TLSv12
        )
        sec_protocol_options_set_max_tls_protocol_version(
            tls.securityProtocolOptions,
            .TLSv12
        )
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(
                rawValue: UInt16(TLS_DHE_PSK_WITH_AES_128_GCM_SHA256)
            )!
        )
        // Windows hosts (Electron/BoringSSL) serve ECDHE-PSK-CHACHA20-POLY1305; keep DHE-PSK first
        // so Mac-to-Mac and iOS-to-Mac connections continue negotiating their original suite.
        sec_protocol_options_append_tls_ciphersuite(
            tls.securityProtocolOptions,
            tls_ciphersuite_t(
                rawValue: UInt16(TLS_ECDHE_PSK_WITH_CHACHA20_POLY1305_SHA256)
            )!
        )
        return NWParameters(tls: tls, tcp: NWProtocolTCP.Options())
    }

    /// Exchanges a single-use pairing ticket over forward-secret Direct-LAN TLS-PSK (`cantrip-ticket-v1`).
    static func exchangePairingTicket(_ ticket: String, at address: String) async throws -> String {
        guard let (host, port) = CantripDirectAddress.split(address),
              let nwPort = NWEndpoint.Port(rawValue: port) else {
            throw ServerConfigurationError(message: "Invalid direct pairing bootstrap address.")
        }
        let bodyData = try JSONSerialization.data(withJSONObject: ["ticket": ticket])
        let head = "POST /api/v1/pair/exchange HTTP/1.1\r\n"
            + "Host: \(host):\(port)\r\n"
            + "Content-Type: application/json\r\n"
            + "Content-Length: \(bodyData.count)\r\n"
            + "Connection: close\r\n\r\n"
        var requestData = Data(head.utf8)
        requestData.append(bodyData)

        let connection = NWConnection(
            host: NWEndpoint.Host(host),
            port: nwPort,
            using: ticketParameters(ticket: ticket)
        )
        let queue = DispatchQueue(label: "com.cantrip.pair-ticket-exchange")
        let responseData: Data = try await withCheckedThrowingContinuation { continuation in
            let lock = NSLock()
            var finished = false
            var received = Data()
            func finish(_ result: Result<Data, Error>) {
                let first = lock.withLock { () -> Bool in
                    if finished { return false }
                    finished = true
                    return true
                }
                guard first else { return }
                connection.cancel()
                continuation.resume(with: result)
            }
            queue.asyncAfter(deadline: .now() + 8) { // check:allow-timer: bounded 8s timeout for single-use LAN pairing ticket exchange
                finish(.failure(ServerConfigurationError(message: "Timed out exchanging pairing ticket over local network.")))
            }
            func receiveNext() {
                connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { data, _, isComplete, error in
                    if let data { received.append(data) }
                    if isComplete || error != nil {
                        if !received.isEmpty {
                            finish(.success(received))
                        } else {
                            finish(.failure(error ?? ServerConfigurationError(message: "Empty response from pairing bootstrap listener.")))
                        }
                    } else {
                        receiveNext()
                    }
                }
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready:
                    connection.send(content: requestData, completion: .contentProcessed { error in
                        if let error { finish(.failure(error)); return }
                        receiveNext()
                    })
                case .failed(let error):
                    finish(.failure(error))
                default:
                    break
                }
            }
            connection.start(queue: queue)
        }
        let delimiter = Data([13, 10, 13, 10])
        guard let split = responseData.range(of: delimiter),
              let headerText = String(data: responseData[..<split.lowerBound], encoding: .utf8),
              let statusLine = headerText.split(separator: "\r\n").first,
              let statusCode = statusLine.split(separator: " ").dropFirst().first.flatMap({ Int($0) }) else {
            throw ServerConfigurationError(message: "Malformed pairing exchange response from host.")
        }
        let jsonBody = (try? JSONSerialization.jsonObject(with: responseData[split.upperBound...])) as? [String: Any]
        guard statusCode == 200, let bearer = jsonBody?["token"] as? String, !bearer.isEmpty else {
            let reason = (jsonBody?["error"] as? String) ?? "HTTP \(statusCode)"
            throw ServerConfigurationError(message: "Pairing ticket exchange failed: \(reason)")
        }
        return bearer
    }

    static func tokenFingerprint(_ token: String) -> String {
        SHA256.hash(data: Data(token.utf8))
            .prefix(8)
            .map { String(format: "%02x", $0) }
            .joined()
    }
}

final class CantripLANBrowser {
    var onEndpointsChanged: (([NWEndpoint]) -> Void)?
    /// All discovered Cantrip services grouped by TXT `id` (8-byte token fingerprint hex).
    var onAllEndpointsChanged: (([String: [NWEndpoint]]) -> Void)?

    let queue = DispatchQueue(label: "com.cantrip.remote-discovery")
    var browser: NWBrowser?

    func start(token: String?) {
        stop()
        let fingerprint = token.map(CantripLANProtocol.tokenFingerprint)
        let browser = NWBrowser(
            for: .bonjourWithTXTRecord(
                type: CantripLANProtocol.serviceType,
                domain: nil
            ),
            using: NWParameters()
        )
        browser.browseResultsChangedHandler = { [weak self, weak browser] results, _ in
            guard let self, let browser, self.browser === browser else { return }
            var byFingerprint: [String: [NWEndpoint]] = [:]
            for result in results {
                guard case .bonjour(let record) = result.metadata,
                      record["v"] == "1",
                      let id = record["id"], !id.isEmpty
                else { continue }
                byFingerprint[id, default: []].append(result.endpoint)
            }
            for key in byFingerprint.keys {
                byFingerprint[key]?.sort { $0.debugDescription < $1.debugDescription }
            }
            let endpoints = fingerprint.flatMap { byFingerprint[$0] } ?? []
            DispatchQueue.main.async { [weak self, weak browser] in
                guard let self, let browser, self.browser === browser else { return }
                self.onAllEndpointsChanged?(byFingerprint)
                self.onEndpointsChanged?(endpoints)
            }
        }
        browser.stateUpdateHandler = { [weak self, weak browser] state in
            guard let self, let browser, self.browser === browser else { return }
            if case .failed = state {
                DispatchQueue.main.async { [weak self, weak browser] in
                    guard let self, let browser, self.browser === browser else { return }
                    self.onAllEndpointsChanged?([:])
                    self.onEndpointsChanged?([])
                }
            }
        }
        self.browser = browser
        browser.start(queue: queue)
    }

    func stop() {
        browser?.stateUpdateHandler = nil
        browser?.browseResultsChangedHandler = nil
        browser?.cancel()
        browser = nil
    }
}

struct CantripLANResponse {
    let statusCode: Int
    let body: Data
    /// The answer's entity tag, for the next read's If-None-Match.
    var etag: String? = nil
    /// `X-Cantrip-Coordinator`, from a cluster's device.
    var coordinator: String? = nil
}

final class CantripLANRequest: @unchecked Sendable {
    let endpoint: NWEndpoint
    let proof: CantripClusterProof
    let requestData: Data
    let timeout: TimeInterval
    let connectTimeout: TimeInterval
    let isDirect: Bool
    let queue = DispatchQueue(label: "com.cantrip.remote-request")
    var connection: NWConnection?
    var continuation: CheckedContinuation<CantripLANResponse, Error>?
    var responseBuffer = Data()
    var isCancelled = false
    var isComplete = false
    var isReady = false

    init(endpoint: NWEndpoint, token: String, method: String, path: String, body: Data?,
         extraHeaders: [String: String] = [:],
         networkProfile: CantripNetworkProfile = CantripNetworkMonitor.shared.currentProfile,
         proof: CantripClusterProof? = nil, timeout limit: TimeInterval? = nil) {
        self.endpoint = endpoint
        let proof = proof ?? .token(token)
        self.proof = proof
        let payload = body ?? Data()
        let limits = networkProfile.limits
        // Bonjour peers are `.service` endpoints on this Wi-Fi. A saved direct address (`.hostPort`)
        // may cross a Tailscale subnet route (or cellular DERP), so its connect/read deadlines scale
        // with the active network profile.
        if case .hostPort = endpoint { isDirect = true } else { isDirect = false }
        connectTimeout = isDirect ? limits.lanDirectConnect : 2
        timeout = limit ?? (method == "GET"
            ? (CantripRemoteAPI.isContentRead(method: method, path: path) ? limits.contentStall : isDirect ? limits.lanDirectRead : 2)
            : (payload.count > 256 * 1024 || CantripRemoteAPI.isUploadRoute(path) ? 60
                : CantripRemoteAPI.isSlowWrite(method: method, path: path) ? 95 : limits.writeStall))
        let reservedHeaders: Set<String> = [
            "host", "authorization", "accept", "accept-encoding", "content-type", "content-length", "connection",
        ]
        var extra = ""
        for (name, value) in extraHeaders.sorted(by: { $0.key < $1.key }) {
            let trimmedName = name.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedName.isEmpty,
                  !reservedHeaders.contains(trimmedName.lowercased()),
                  trimmedName.unicodeScalars.allSatisfy({
                      $0.isASCII && ($0.value >= 0x21 && $0.value <= 0x7E) && !"()<>@,;:\\\"/[]?={}".unicodeScalars.contains($0)
                  }) else { continue }
            let safeValue = value.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: "")
            extra += "\(trimmedName): \(safeValue)\r\n"
        }
        let header = """
        \(method) \(path) HTTP/1.1\r
        Host: cantrip.local\r
        Authorization: Bearer \(proof.bearer)\r
        Accept: application/json\r
        Accept-Encoding: gzip\r
        Content-Type: \(method == "PUT" && CantripRemoteAPI.isUploadRoute(path) ? "application/octet-stream" : "application/json")\r
        Content-Length: \(payload.count)\r
        \(extra)Connection: close\r
        \r

        """
        var requestData = Data(header.utf8)
        requestData.append(payload)
        self.requestData = requestData
    }

    func run() async throws -> CantripLANResponse {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                queue.async {
                    guard !self.isCancelled else {
                        continuation.resume(throwing: CancellationError())
                        return
                    }
                    self.continuation = continuation
                    self.start()
                }
            }
        } onCancel: {
            self.cancel()
        }
    }

    func cancel() {
        queue.async {
            self.isCancelled = true
            self.finish(.failure(CancellationError()))
        }
    }

    func start() {
        let connection = NWConnection(
            to: endpoint,
            using: CantripLANProtocol.parameters(proof: proof)
        )
        self.connection = connection
        connection.stateUpdateHandler = { [weak self] state in
            guard let self else { return }
            switch state {
            case .ready:
                self.isReady = true
                self.sendRequest()
            case .failed(let error):
                self.finish(.failure(CantripRemoteError.transport(
                    error.localizedDescription
                )))
            case .cancelled where !self.isComplete:
                self.finish(.failure(
                    self.isCancelled
                        ? CancellationError()
                        : CantripRemoteError.transport("The local connection closed.")
                ))
            default:
                break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + connectTimeout) { [weak self] in
            guard let self, !self.isReady, !self.isComplete else { return }
            self.finish(.failure(CantripRemoteError.transport(
                "The local connection timed out."
            )))
        }
        queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
            guard let self, !self.isComplete else { return }
            self.finish(.failure(CantripRemoteError.transport(
                "The local connection timed out."
            )))
        }
    }

    func sendRequest() {
        guard let connection else { return }
        connection.send(content: requestData, completion: .contentProcessed { [weak self] error in
            guard let self else { return }
            if let error {
                self.finish(.failure(CantripRemoteError.transport(
                    error.localizedDescription
                )))
            } else {
                self.receiveResponse()
            }
        })
    }

    func receiveResponse() {
        connection?.receive(
            minimumIncompleteLength: 1,
            maximumLength: 64 * 1024
        ) { [weak self] data, _, complete, error in
            guard let self, !self.isComplete else { return }
            if let data {
                self.responseBuffer.append(data)
            }
            do {
                if let response = try self.parseResponse() {
                    self.finish(.success(response))
                } else if let error {
                    self.finish(.failure(CantripRemoteError.transport(
                        error.localizedDescription
                    )))
                } else if complete {
                    self.finish(.failure(CantripRemoteError.invalidResponse))
                } else {
                    self.receiveResponse()
                }
            } catch {
                self.finish(.failure(error))
            }
        }
    }

    func parseResponse() throws -> CantripLANResponse? {
        let separator = Data("\r\n\r\n".utf8)
        guard let headerRange = responseBuffer.range(of: separator) else {
            guard responseBuffer.count <= 64 * 1024 else {
                throw CantripRemoteError.invalidResponse
            }
            return nil
        }
        guard let header = String(
            data: responseBuffer[..<headerRange.lowerBound],
            encoding: .utf8
        ) else {
            throw CantripRemoteError.invalidResponse
        }
        let lines = header.components(separatedBy: "\r\n")
        let statusParts = lines.first?.split(separator: " ", maxSplits: 2) ?? []
        guard statusParts.count >= 2, let statusCode = Int(statusParts[1]) else {
            throw CantripRemoteError.invalidResponse
        }
        return try Self.response(statusCode: statusCode, headerLines: lines.dropFirst(),
                                 buffer: responseBuffer, bodyStart: headerRange.upperBound)
    }

    /// The body once all of it has arrived (nil before then), decoded when the host gzipped it.
    static func response(statusCode: Int, headerLines: ArraySlice<String>, buffer: Data,
                         bodyStart: Int) throws -> CantripLANResponse? {
        var fields: [String: String] = [:]
        for line in headerLines {
            let parts = line.split(separator: ":", maxSplits: 1)
            guard parts.count == 2 else { continue }
            fields[parts[0].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
                = parts[1].trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let limit = 32 * 1024 * 1024
        guard let contentLength = fields["content-length"].flatMap(Int.init),
              contentLength >= 0, contentLength <= limit else {
            throw CantripRemoteError.invalidResponse
        }
        guard buffer.count - bodyStart >= contentLength else { return nil }
        guard let body = CantripGzip.body(buffer.subdata(in: bodyStart..<(bodyStart + contentLength)),
                                          contentEncoding: fields["content-encoding"], limit: limit) else {
            throw CantripRemoteError.invalidResponse
        }
        return CantripLANResponse(statusCode: statusCode, body: body, etag: fields["etag"],
                                  coordinator: fields["x-cantrip-coordinator"])
    }

    func finish(_ result: Result<CantripLANResponse, Error>) {
        guard !isComplete else { return }
        isComplete = true
        connection?.stateUpdateHandler = nil
        connection?.cancel()
        connection = nil
        let continuation = continuation
        self.continuation = nil
        continuation?.resume(with: result)
    }
}

enum CantripHistoryWindow {
    static let recentExchanges = 3
    /// The open tab keeps messages it has shown, up to this many, as new ones arrive.
    static let maximumShownMessages = 150
}

