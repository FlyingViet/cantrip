import Foundation

/// Where this watch reaches its Mac, saved after setup. Nothing here is secret: requests are
/// signed with the device key, which stays in the keychain.
struct CantripWatchConfiguration: Equatable {
    var deviceID: String
    var tailnet: URL
    var internet: URL?
    var serverName: String?
}

enum WatchSettings {
    private static let deviceIDKey = "cantrip.watch.deviceID"
    private static let tailnetKey = "cantrip.watch.tailnet"
    private static let internetKey = "cantrip.watch.internet"
    private static let serverKey = "cantrip.watch.server"
    private static let lastRouteKey = "cantrip.watch.lastRoute"
    private static let mascotProfileKey = "cantrip.watch.mascotProfile"
    private static let mascotCatalogKey = "cantrip.watch.mascotCatalog"
    private static let mascotCatalogRevKey = "cantrip.watch.mascotCatalogRev"
    static let speakRepliesKey = "cantrip.watch.speakReplies"
    static let faceModeEnabledKey = "cantrip.watch.faceModeEnabled"
    static let pendantAlwaysOnKey = "cantrip.watch.pendantAlwaysOnEnabled"

    private static var defaults: UserDefaults { .standard }

    static var configuration: CantripWatchConfiguration? {
        #if DEBUG
        if let qa = WatchQA.current { return qa.configuration }
        #endif
        guard let deviceID = defaults.string(forKey: deviceIDKey), !deviceID.isEmpty,
              let tailnet = CantripWatchURL.origin(defaults.string(forKey: tailnetKey))
        else { return nil }
        return CantripWatchConfiguration(
            deviceID: deviceID,
            tailnet: tailnet,
            internet: CantripWatchURL.origin(defaults.string(forKey: internetKey)),
            serverName: defaults.string(forKey: serverKey)
        )
    }

    static func save(_ configuration: CantripWatchConfiguration) {
        defaults.set(configuration.deviceID, forKey: deviceIDKey)
        defaults.set(configuration.tailnet.absoluteString, forKey: tailnetKey)
        defaults.set(configuration.internet?.absoluteString, forKey: internetKey)
        defaults.set(configuration.serverName, forKey: serverKey)
        defaults.removeObject(forKey: lastRouteKey)
    }

    static func clear() {
        for key in [deviceIDKey, tailnetKey, internetKey, serverKey, lastRouteKey] {
            defaults.removeObject(forKey: key)
        }
    }

    static func saveInternet(_ url: URL?) {
        #if DEBUG
        if WatchQA.current != nil { return }
        #endif
        defaults.set(url?.absoluteString, forKey: internetKey)
    }

    static var lastRoute: CantripWatchRoute? {
        get { defaults.string(forKey: lastRouteKey).flatMap(CantripWatchRoute.init(rawValue:)) }
        set { defaults.set(newValue?.rawValue, forKey: lastRouteKey) }
    }

    static var speakReplies: Bool {
        get { defaults.object(forKey: speakRepliesKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: speakRepliesKey) }
    }

    static var faceModeEnabled: Bool {
        get { defaults.object(forKey: faceModeEnabledKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: faceModeEnabledKey) }
    }

    /// Keeps the active mascot (Luma / dynamic pack / plush outfit) full-screen and OLED-dimmed
    /// while `isLuminanceReduced` is true — ideal when wearing Apple Watch off-wrist as a pendant.
    static var pendantAlwaysOnEnabled: Bool {
        get { defaults.object(forKey: pendantAlwaysOnKey) as? Bool ?? true }
        set { defaults.set(newValue, forKey: pendantAlwaysOnKey) }
    }

    static var cachedMascotProfile: CantripHostMascotProfile {
        get {
            guard let data = defaults.data(forKey: mascotProfileKey),
                  let decoded = try? JSONDecoder().decode(CantripHostMascotProfile.self, from: data) else {
                return .defaultProfile
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: mascotProfileKey)
            }
        }
    }

    static var cachedMascotCatalog: [CantripHostMascotSummary] {
        get {
            guard let data = defaults.data(forKey: mascotCatalogKey),
                  let decoded = try? JSONDecoder().decode([CantripHostMascotSummary].self, from: data),
                  !decoded.isEmpty else {
                return [.lumaSummary]
            }
            return decoded
        }
        set {
            if let data = try? JSONEncoder().encode(newValue) {
                defaults.set(data, forKey: mascotCatalogKey)
            }
        }
    }

    static var cachedMascotCatalogRevision: String? {
        get { defaults.string(forKey: mascotCatalogRevKey) }
        set { defaults.set(newValue, forKey: mascotCatalogRevKey) }
    }

    static func cachedMascotPackURL(id: String) -> URL? {
        guard let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first else { return nil }
        let dir = caches.appendingPathComponent("CantripWatchMascots", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appendingPathComponent("\(id).json")
    }

    static func saveMascotPackPayload(_ payload: CantripHostMascotPackPayload) {
        guard let url = cachedMascotPackURL(id: payload.id),
              let data = try? JSONEncoder().encode(payload) else { return }
        try? data.write(to: url, options: .atomic)
    }

    static func loadMascotPackPayload(id: String) -> CantripHostMascotPackPayload? {
        guard let url = cachedMascotPackURL(id: id),
              let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(CantripHostMascotPackPayload.self, from: data)
    }

    static func signer() throws -> CantripDeviceSigner {
        #if DEBUG
        if let qa = WatchQA.current { return qa.signer }
        #endif
        return try WatchDeviceKey.loadOrCreate()
    }
}
