import CoreLocation
import Foundation
import SwiftUI
import WatchKit

/// Where this Apple Watch is, sent with a voice turn or full-duplex session while "Share location"
/// is on. Matches the Mac host's `RemoteClientLocation` payload (`CantripClientLocation` on iOS).
struct CantripWatchLocation: Encodable, Equatable, Sendable {
    static let deviceName = "Apple Watch"

    let latitude: Double
    let longitude: Double
    let label: String?
    let accuracy: Double?
    let precise: Bool
    let timeZone: String
    /// Seconds since the fix; the Mac ignores one older than 15 minutes.
    let age: Int
    let device: String
    /// Optional battery percentage (0...100), omitted when unavailable.
    let battery: Int?

    /// Coarse fixes are rounded to 0.01° (about 1 km) before they leave the watch.
    static func make(
        _ location: CLLocation,
        label: String?,
        precise: Bool,
        device: String = deviceName,
        battery: Int? = nil,
        now: Date = Date(),
        timeZone: TimeZone = .current
    ) -> CantripWatchLocation {
        let round = { (value: Double) in
            precise ? (value * 100_000).rounded() / 100_000 : (value * 100).rounded() / 100
        }
        let accuracy = location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil
        let validBattery = battery.flatMap { (0...100).contains($0) ? $0 : nil }
        return CantripWatchLocation(
            latitude: round(location.coordinate.latitude),
            longitude: round(location.coordinate.longitude),
            label: label,
            accuracy: precise ? accuracy.map { $0.rounded() } : max(accuracy ?? 1_000, 1_000).rounded(),
            precise: precise,
            timeZone: timeZone.identifier,
            age: max(0, Int(now.timeIntervalSince(location.timestamp).rounded())),
            device: device,
            battery: validBattery
        )
    }

    var jsonObject: [String: Any] {
        var obj: [String: Any] = [
            "latitude": latitude,
            "longitude": longitude,
            "precise": precise,
            "timeZone": timeZone,
            "age": age,
            "device": device,
        ]
        if let label { obj["label"] = label }
        if let accuracy { obj["accuracy"] = accuracy }
        if let battery { obj["battery"] = battery }
        return obj
    }

    /// Base64-encoded UTF-8 JSON for `X-Cantrip-Location` on binary audio uploads.
    func encodedHeaderValue() -> String? {
        guard let data = try? JSONEncoder().encode(self) else { return nil }
        return data.base64EncodedString()
    }
}

/// Watch Settings › Location: "Share location" (off by default) and "Precise location" (off by
/// default). Mirrors iOS `CantripLocationSharing`: When-In-Use permission only, one fix at a time
/// (never in the background), reused for up to 15 minutes, rounded to ~1 km unless Precise is on.
@MainActor
final class WatchLocationSharing: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = WatchLocationSharing()
    static let enabledKey = "cantrip.watch.location.share"
    static let preciseKey = "cantrip.watch.location.precise"
    static let maximumAge: TimeInterval = 15 * 60
    /// Tests replace this to supply a fixed location (or none) without touching CoreLocation.
    static var provider: () async -> CantripWatchLocation? = { await shared.locationForRequest() }

    enum State: Equatable {
        case off, needsPermission, denied, finding, unavailable
        case found(String)
    }

    @Published private(set) var state: State = .off

    private let defaults: UserDefaults
    private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()
    private var fix: (location: CLLocation, label: String?, precise: Bool)?
    private var waiters: [CheckedContinuation<CLLocation?, Never>] = []
    private var request = 0

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        super.init()
    }

    var isEnabled: Bool { defaults.bool(forKey: Self.enabledKey) }
    var isPrecise: Bool { defaults.bool(forKey: Self.preciseKey) }

    private var isAuthorized: Bool {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            return true
        default:
            return false
        }
    }

    /// Settings turned sharing on or changed precision: ask for When-In-Use permission, then find.
    func settingsChanged() {
        fix = nil
        guard isEnabled else {
            resolve(nil)
            state = .off
            return
        }
        switch manager.authorizationStatus {
        case .notDetermined:
            state = .needsPermission
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            state = .denied
        default:
            Task { _ = await currentFix(timeout: isPrecise ? 8 : 5) }
        }
    }

    /// Warms a fresh fix in the background when the watch app becomes active and permission is
    /// already granted, keeping voice startup fast without prompting unexpectedly.
    func warmIfEnabled() {
        guard isEnabled, isAuthorized else { return }
        if let fix, fix.precise == isPrecise, Date().timeIntervalSince(fix.location.timestamp) < Self.maximumAge {
            return
        }
        Task { _ = await currentFix(timeout: isPrecise ? 5 : 3) }
    }

    func clearCache() {
        fix = nil
    }

    /// Optional hook invoked when a fresh GPS fix is acquired (used for throttled host updates).
    var onFixUpdated: ((CantripWatchLocation) -> Void)?

    /// Reads the Watch's battery percentage (0...100), or `nil` when unavailable (e.g. simulator).
    static func currentBatteryPercent() -> Int? {
        let device = WKInterfaceDevice.current()
        if !device.isBatteryMonitoringEnabled {
            device.isBatteryMonitoringEnabled = true
        }
        let level = device.batteryLevel
        guard level >= 0, level.isFinite else { return nil }
        return min(100, max(0, Int((level * 100).rounded())))
    }

    /// The location for an outgoing Watch voice turn or duplex session; nil when sharing is off,
    /// not allowed, or no fix arrives in time.
    func locationForRequest() async -> CantripWatchLocation? {
        guard isEnabled, let fix = await currentFix(timeout: isPrecise ? 5 : 3) else { return nil }
        return CantripWatchLocation.make(
            fix.location,
            label: fix.label,
            precise: fix.precise,
            battery: Self.currentBatteryPercent()
        )
    }

    private func currentFix(timeout: TimeInterval) async -> (location: CLLocation, label: String?, precise: Bool)? {
        let precise = isPrecise
        if let fix, fix.precise == precise, Date().timeIntervalSince(fix.location.timestamp) < Self.maximumAge {
            return fix
        }
        guard isAuthorized else {
            state = manager.authorizationStatus == .notDetermined ? .needsPermission : .denied
            if manager.authorizationStatus == .notDetermined {
                manager.requestWhenInUseAuthorization()
            }
            return nil
        }
        state = .finding
        manager.desiredAccuracy = precise ? kCLLocationAccuracyBest : kCLLocationAccuracyKilometer
        guard let location = await oneLocation(timeout: timeout) else {
            state = .unavailable
            return nil
        }
        let label = await placeName(location)
        let newFix = (location: location, label: label, precise: precise)
        if isEnabled, isPrecise == precise {
            fix = newFix
            let payload = CantripWatchLocation.make(
                location,
                label: label,
                precise: precise,
                battery: Self.currentBatteryPercent()
            )
            onFixUpdated?(payload)
        }
        state = .found(label ?? String(format: "%.2f, %.2f", location.coordinate.latitude, location.coordinate.longitude))
        return newFix
    }

    private func oneLocation(timeout: TimeInterval) async -> CLLocation? {
        request += 1
        let current = request
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                waiters.append(continuation)
                if waiters.count == 1 { manager.requestLocation() }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard let self, self.request == current else { return }
                    self.resolve(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                guard let self, self.request == current else { return }
                self.resolve(nil)
            }
        }
    }

    private func resolve(_ location: CLLocation?) {
        let pending = waiters
        waiters = []
        pending.forEach { $0.resume(returning: location) }
    }

    /// "Mountain View, CA, United States" via Apple's geocoder with a short cap so voice never stalls.
    private func placeName(_ location: CLLocation, timeout: TimeInterval = 2.0) async -> String? {
        let geocoder = CLGeocoder()
        let mark: CLPlacemark? = await withTaskGroup(of: CLPlacemark?.self) { group in
            group.addTask {
                try? await geocoder.reverseGeocodeLocation(location).first
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(timeout))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            geocoder.cancelGeocode()
            return first
        }
        guard let mark else { return nil }
        let parts = [mark.locality ?? mark.subAdministrativeArea, mark.administrativeArea, mark.country].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor in self.resolve(latest) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.resolve(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.isEnabled else { return }
            switch manager.authorizationStatus {
            case .notDetermined: self.state = .needsPermission
            case .denied, .restricted: self.state = .denied
            default: if self.fix == nil { _ = await self.currentFix(timeout: self.isPrecise ? 8 : 5) }
            }
        }
    }

    static func statusText(_ state: State) -> String {
        switch state {
        case .off: return "Off"
        case .needsPermission: return "Allow location access on your watch"
        case .denied: return "Location access is off in Watch Settings"
        case .finding: return "Finding…"
        case .unavailable: return "Location unavailable right now"
        case .found(let place): return place
        }
    }
}
