import CoreLocation
import Foundation

/// Optional host-side forwarder that posts incoming Apple Watch GPS fixes to a Home Assistant
/// instance's `device_tracker.see` service (`POST <baseURL>/api/services/device_tracker/see`),
/// creating or updating a real GPS `device_tracker` entity without requiring a Watch HA app or
/// cloud polling.
///
/// Configured locally via `~/.config/cantrip/home-assistant.json` (mode 0600, disabled when absent).
/// All calls run asynchronously with a short timeout and isolated error handling so failures never
/// block or fail Watch voice/duplex turns. Never logs tokens or full GPS coordinates.
final class HomeAssistantLocationForwarder: @unchecked Sendable {
    static let shared = HomeAssistantLocationForwarder()
    static let defaultTimeout: TimeInterval = 5
    static let defaultMinimumInterval: TimeInterval = 30
    static let significantMovementMeters: Double = 50

    static var defaultConfigURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".config/cantrip/home-assistant.json")
    }

    struct RawConfig: Decodable, Equatable, Sendable {
        var enabled: Bool?
        var baseURL: String?
        var token: String?
        var envFile: String?
        var defaultDevID: String?
        var deviceIDs: [String: String]?
        var hostName: String?
    }

    struct ResolvedConfig: Equatable, Sendable {
        let baseURL: URL
        let token: String
        let defaultDevID: String?
        /// Lowercased Watch device UUID -> sanitized Home Assistant `dev_id`.
        let deviceIDs: [String: String]
        let hostName: String?
    }

    typealias Transport = @Sendable (URLRequest) async throws -> (Data, URLResponse)

    private struct LastSent: Equatable {
        let at: Date
        let latitude: Double
        let longitude: Double
        let precise: Bool
    }

    private let configURLProvider: () -> URL
    private let transport: Transport
    private let minimumInterval: TimeInterval
    private let now: () -> Date
    private let lock = NSLock()
    private var lastSentByDevID: [String: LastSent] = [:]

    init(
        configURL: @escaping () -> URL = { HomeAssistantLocationForwarder.defaultConfigURL },
        minimumInterval: TimeInterval = HomeAssistantLocationForwarder.defaultMinimumInterval,
        now: @escaping () -> Date = Date.init,
        transport: Transport? = nil
    ) {
        self.configURLProvider = configURL
        self.minimumInterval = minimumInterval
        self.now = now
        if let transport {
            self.transport = transport
        } else {
            let configuration = URLSessionConfiguration.ephemeral
            configuration.timeoutIntervalForRequest = Self.defaultTimeout
            configuration.timeoutIntervalForResource = Self.defaultTimeout
            configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
            let session = URLSession(configuration: configuration)
            self.transport = { request in try await session.data(for: request) }
        }
    }

    // MARK: - Config & Env Parsing

    /// Loads and resolves Home Assistant forwarding config from `url`. Returns `nil` when absent,
    /// disabled, or incomplete.
    static func loadConfig(from url: URL) -> ResolvedConfig? {
        guard let data = try? Data(contentsOf: url),
              let raw = try? JSONDecoder().decode(RawConfig.self, from: data),
              raw.enabled == true else {
            return nil
        }
        var env: [String: String] = [:]
        if let rawEnvPath = raw.envFile?.trimmingCharacters(in: .whitespacesAndNewlines), !rawEnvPath.isEmpty {
            let envURL = expandPath(rawEnvPath)
            if let text = try? String(contentsOf: envURL, encoding: .utf8) {
                env = parseEnvFile(text)
            }
        }
        let rawBaseURL = nonEmpty(raw.baseURL) ?? nonEmpty(env["HA_URL"])
        let token = nonEmpty(raw.token) ?? nonEmpty(env["HA_TOKEN"])
        guard let rawBaseURL, let baseURL = normalizedBaseURL(rawBaseURL), let token else {
            return nil
        }

        let defaultDevID = sanitizeDevID(raw.defaultDevID)
        var mapped: [String: String] = [:]
        for (watchID, haDevID) in raw.deviceIDs ?? [:] {
            let key = watchID.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if !key.isEmpty, let clean = sanitizeDevID(haDevID) {
                mapped[key] = clean
            }
        }
        guard defaultDevID != nil || !mapped.isEmpty else { return nil }
        return ResolvedConfig(
            baseURL: baseURL,
            token: token,
            defaultDevID: defaultDevID,
            deviceIDs: mapped,
            hostName: nonEmpty(raw.hostName)
        )
    }

    /// Parses simple `KEY=VALUE` / `export KEY="VALUE"` environment files (ignoring `#` comments).
    static func parseEnvFile(_ text: String) -> [String: String] {
        var result: [String: String] = [:]
        for rawLine in text.components(separatedBy: .newlines) {
            var line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty, !line.hasPrefix("#") else { continue }
            if line.hasPrefix("export "), line.count > 7 {
                line = String(line.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            guard let eq = line.firstIndex(of: "=") else { continue }
            let key = line[..<eq].trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else { continue }
            var value = line[line.index(after: eq)...].trimmingCharacters(in: .whitespaces)
            if value.count >= 2,
               (value.hasPrefix("\"") && value.hasSuffix("\""))
                || (value.hasPrefix("'") && value.hasSuffix("'")) {
                value = String(value.dropFirst().dropLast())
            }
            result[key] = value
        }
        return result
    }

    /// Normalizes a Home Assistant `dev_id` to lowercase `[a-z0-9_]` (max 64 chars).
    static func sanitizeDevID(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let lowered = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        var out = ""
        var lastWasUnderscore = false
        for scalar in lowered.unicodeScalars {
            if (scalar >= "a" && scalar <= "z") || (scalar >= "0" && scalar <= "9") {
                out.unicodeScalars.append(scalar)
                lastWasUnderscore = false
            } else if scalar == "_" || scalar == "-" || scalar == " " {
                if !out.isEmpty && !lastWasUnderscore {
                    out.append("_")
                    lastWasUnderscore = true
                }
            }
        }
        while out.hasSuffix("_") { out.removeLast() }
        return out.isEmpty ? nil : String(out.prefix(64))
    }

    static func resolveDevID(watchDeviceID: String?, config: ResolvedConfig) -> String? {
        if let id = nonEmpty(watchDeviceID)?.lowercased(), let mapped = config.deviceIDs[id] {
            return mapped
        }
        return config.defaultDevID
    }

    /// Builds the Home Assistant `device_tracker.see` JSON payload.
    /// Deliberately omits `location_name` so Home Assistant resolves zones from `gps` + `gps_accuracy`.
    static func buildPayload(
        location: RemoteClientLocation,
        devID: String,
        hostName: String?
    ) -> [String: Any] {
        let accuracyMeters: Int
        if let raw = location.accuracyMeters, raw.isFinite, raw > 0 {
            accuracyMeters = max(1, Int(raw.rounded()))
        } else {
            accuracyMeters = location.precise ? 15 : 1_000
        }
        var payload: [String: Any] = [
            "dev_id": devID,
            "gps": [location.latitude, location.longitude],
            "gps_accuracy": accuracyMeters,
        ]
        if let host = nonEmpty(hostName) {
            payload["host_name"] = host
        }
        if let battery = location.battery, (0...100).contains(battery) {
            payload["battery"] = battery
        }
        return payload
    }

    static func endpointURL(baseURL: URL) -> URL? {
        guard var components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false) else { return nil }
        var path = components.path
        while path.hasSuffix("/") { path.removeLast() }
        components.path = path + "/api/services/device_tracker/see"
        components.query = nil
        components.fragment = nil
        return components.url
    }

    // MARK: - Forwarding

    /// Fire-and-forget forwarding for Watch location ingestion paths; never blocks or throws.
    func forwardAsync(
        _ location: RemoteClientLocation?,
        watchDeviceID: String? = nil,
        watchName: String? = nil
    ) {
        guard let location, watchDeviceID != nil || location.device == "Apple Watch" else { return }
        Task.detached(priority: .utility) { [weak self] in
            _ = await self?.forward(location, watchDeviceID: watchDeviceID, watchName: watchName)
        }
    }

    /// Sends one GPS fix to Home Assistant's `device_tracker.see` service when configured and not
    /// throttled. Returns `true` on HTTP 2xx, `false` when disabled, throttled, or failed.
    @discardableResult
    func forward(
        _ location: RemoteClientLocation,
        watchDeviceID: String? = nil,
        watchName: String? = nil
    ) async -> Bool {
        guard let config = Self.loadConfig(from: configURLProvider()),
              let devID = Self.resolveDevID(watchDeviceID: watchDeviceID, config: config),
              let url = Self.endpointURL(baseURL: config.baseURL) else {
            return false
        }
        let timestamp = now()
        guard let claimed = claimSendSlot(devID: devID, location: location, at: timestamp) else {
            return false
        }
        let payload = Self.buildPayload(
            location: location,
            devID: devID,
            hostName: config.hostName ?? Self.nonEmpty(watchName)
        )
        guard JSONSerialization.isValidJSONObject(payload),
              let body = try? JSONSerialization.data(withJSONObject: payload) else {
            releaseSendSlot(devID: devID, claimed: claimed)
            return false
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: Self.defaultTimeout)
        request.httpMethod = "POST"
        request.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = body

        do {
            let (_, response) = try await transport(request)
            guard let http = response as? HTTPURLResponse else {
                releaseSendSlot(devID: devID, claimed: claimed)
                Log.write("ha-location: device_tracker.see failed for \(devID) (non-HTTP response)")
                return false
            }
            guard (200..<300).contains(http.statusCode) else {
                releaseSendSlot(devID: devID, claimed: claimed)
                Log.write("ha-location: device_tracker.see failed for \(devID) (HTTP \(http.statusCode))")
                return false
            }
            return true
        } catch {
            releaseSendSlot(devID: devID, claimed: claimed)
            Log.write("ha-location: device_tracker.see request failed for \(devID): \(error.localizedDescription)")
            return false
        }
    }

    func resetThrottle() {
        lock.withLock { lastSentByDevID.removeAll() }
    }

    // MARK: - Private Helpers

    private func claimSendSlot(devID: String, location: RemoteClientLocation, at time: Date) -> LastSent? {
        lock.withLock {
            if let previous = lastSentByDevID[devID] {
                let elapsed = time.timeIntervalSince(previous.at)
                let precisionUpgraded = !previous.precise && location.precise
                let movedMeters = CLLocation(latitude: previous.latitude, longitude: previous.longitude)
                    .distance(from: CLLocation(latitude: location.latitude, longitude: location.longitude))
                if elapsed < minimumInterval && !precisionUpgraded && movedMeters < Self.significantMovementMeters {
                    return nil
                }
            }
            let entry = LastSent(
                at: time,
                latitude: location.latitude,
                longitude: location.longitude,
                precise: location.precise
            )
            lastSentByDevID[devID] = entry
            return entry
        }
    }

    private func releaseSendSlot(devID: String, claimed: LastSent) {
        lock.withLock {
            if lastSentByDevID[devID] == claimed {
                lastSentByDevID.removeValue(forKey: devID)
            }
        }
    }

    private static func normalizedBaseURL(_ raw: String) -> URL? {
        guard var components = URLComponents(string: raw),
              let scheme = components.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = components.host, !host.isEmpty else {
            return nil
        }
        while components.path.hasSuffix("/") { components.path.removeLast() }
        components.query = nil
        components.fragment = nil
        return components.url
    }

    private static func expandPath(_ raw: String) -> URL {
        if raw.hasPrefix("~/") {
            return FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent(String(raw.dropFirst(2)))
        }
        return URL(fileURLWithPath: raw)
    }

    private static func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else {
            return nil
        }
        return trimmed
    }
}
