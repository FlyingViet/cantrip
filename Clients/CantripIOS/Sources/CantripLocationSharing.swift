import CoreLocation
import Foundation
import SwiftUI
#if os(iOS)
import UIKit
#elseif os(macOS)
import AppKit
#endif

/// Where this device is, as sent with one message (`location` on `POST …/messages`) or voice session.
struct CantripClientLocation: Encodable, Equatable, Sendable {
    let latitude: Double
    let longitude: Double
    let label: String?
    let accuracy: Double?
    let precise: Bool
    let timeZone: String
    /// Seconds since the fix; the Mac ignores one older than 15 minutes.
    let age: Int
    let device: String

    /// Coarse fixes are rounded to 0.01° (about 1 km) before they leave the device.
    static func make(_ location: CLLocation, label: String?, precise: Bool, device: String,
                     now: Date = Date(), timeZone: TimeZone = .current) -> CantripClientLocation {
        let round = { (value: Double) in precise ? (value * 100_000).rounded() / 100_000 : (value * 100).rounded() / 100 }
        let accuracy = location.horizontalAccuracy >= 0 ? location.horizontalAccuracy : nil
        return CantripClientLocation(
            latitude: round(location.coordinate.latitude), longitude: round(location.coordinate.longitude),
            label: label, accuracy: precise ? accuracy.map { $0.rounded() } : max(accuracy ?? 1_000, 1_000).rounded(),
            precise: precise, timeZone: timeZone.identifier,
            age: max(0, Int(now.timeIntervalSince(location.timestamp).rounded())), device: device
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
        return obj
    }
}

/// Settings › Location: "Share location with messages" (off by default). While it's on, each
/// message and voice session carries this device's location: When In Use permission only, one fix
/// at a time (never in the background), reused for up to 15 minutes (or 1 minute when Precise is
/// on), about 1 km unless Precise is on. It goes only to the paired Mac.
@MainActor
final class CantripLocationSharing: NSObject, ObservableObject, CLLocationManagerDelegate {
    static let shared = CantripLocationSharing()
    static let enabledKey = "cantrip.location.share"
    static let preciseKey = "cantrip.location.precise"
    static let maximumAge: TimeInterval = 15 * 60
    /// Precise fixes refresh more frequently so moving trips stay current while coarse fixes reuse up to 15 minutes.
    static let preciseMaximumAge: TimeInterval = 60
    /// Tests replace this to send a fixed location (or none).
    static var provider: () async -> CantripClientLocation? = { await shared.locationForMessage() }

    enum State: Equatable {
        case off, needsPermission, denied, finding, unavailable
        case found(String)
    }

    @Published private(set) var state: State = .off
    @Published private(set) var hasFullAccuracy: Bool = true
    @Published private(set) var latestLocation: CantripClientLocation?

    private lazy var manager: CLLocationManager = {
        let manager = CLLocationManager()
        manager.delegate = self
        return manager
    }()
    private let geocoder = CLGeocoder()
    private var fix: (location: CLLocation, label: String?, precise: Bool)?
    private var waiters: [(id: UUID, continuation: CheckedContinuation<CLLocation?, Never>)] = []
    private var request = 0
    private var backgroundRefreshTask: Task<Void, Never>?
    /// Test seams for deterministic non-blocking cache validation without CoreLocation hardware.
    var nowProvider: () -> Date = Date.init
    var authorizationOverrideForTesting: Bool?
    var backgroundRefreshOverrideForTesting: (() -> Void)?

    static var deviceName: String {
        #if os(iOS)
        UIDevice.current.userInterfaceIdiom == .pad ? "iPad" : "iPhone"
        #else
        "Mac"
        #endif
    }

    static func cacheAgeLimit(precise: Bool) -> TimeInterval {
        precise ? preciseMaximumAge : maximumAge
    }

    static func effectivePrecision(requested: Bool, hasFullAccuracy: Bool) -> Bool {
        requested && hasFullAccuracy
    }

    static func accuracySummary(
        for location: CantripClientLocation?,
        preciseRequested: Bool,
        hasFullAccuracy: Bool
    ) -> String? {
        if preciseRequested && !hasFullAccuracy {
            return "Reduced by iOS Settings (~1 km)"
        }
        guard let location else { return nil }
        if location.precise {
            if let meters = location.accuracy {
                return "Precise (~\(max(1, Int(meters.rounded()))) m)"
            }
            return "Precise"
        }
        return "Approximate (~1 km)"
    }

    var isEnabled: Bool { UserDefaults.standard.bool(forKey: Self.enabledKey) }
    var isPrecise: Bool { UserDefaults.standard.bool(forKey: Self.preciseKey) }

    /// Safe to read from Settings UI without creating `CLLocationManager` when sharing is off.
    var isAuthorizedForSharing: Bool {
        guard isEnabled else { return false }
        return isAuthorized
    }

    private var isAuthorized: Bool {
        if let authorizationOverrideForTesting { return authorizationOverrideForTesting }
        switch manager.authorizationStatus {
        case .authorizedAlways: return true
        #if os(iOS)
        case .authorizedWhenInUse: return true
        #endif
        default: return false
        }
    }

    private func refreshAccuracyAuthorization() {
        #if os(iOS)
        if authorizationOverrideForTesting == nil {
            hasFullAccuracy = (manager.accuracyAuthorization == .fullAccuracy)
        }
        #else
        hasFullAccuracy = true
        #endif
    }

    func setCachedFixForTesting(location: CLLocation?, label: String?, precise: Bool) {
        if let location {
            fix = (location: location, label: label, precise: precise)
            latestLocation = CantripClientLocation.make(
                location, label: label, precise: precise, device: Self.deviceName, now: nowProvider()
            )
        } else {
            fix = nil
            latestLocation = nil
        }
    }

    private func triggerBackgroundRefreshIfNeeded() {
        if let backgroundRefreshOverrideForTesting {
            backgroundRefreshOverrideForTesting()
            return
        }
        guard backgroundRefreshTask == nil else { return }
        backgroundRefreshTask = Task { [weak self] in
            guard let self else { return }
            defer { self.backgroundRefreshTask = nil }
            _ = await self.currentFix(forceRefresh: false)
        }
    }

    /// Settings turned sharing on, or changed precision: ask for permission, then find the place.
    func settingsChanged() {
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        fix = nil
        guard isEnabled else {
            resolveAll(nil)
            latestLocation = nil
            state = .off
            return
        }
        refreshAccuracyAuthorization()
        switch manager.authorizationStatus {
        case .notDetermined:
            state = .needsPermission
            manager.requestWhenInUseAuthorization()
        case .denied, .restricted:
            state = .denied
        default:
            triggerBackgroundRefreshIfNeeded()
        }
    }

    /// Refreshes a fix on foreground activation when sharing is already enabled and authorized,
    /// keeping chat sends and voice startup fast without prompting unexpectedly.
    func warmIfEnabled() {
        guard isEnabled, isAuthorized else { return }
        refreshAccuracyAuthorization()
        let effectivePrecise = Self.effectivePrecision(requested: isPrecise, hasFullAccuracy: hasFullAccuracy)
        let maxAge = Self.cacheAgeLimit(precise: effectivePrecise)
        if let fix, fix.precise == effectivePrecise,
           nowProvider().timeIntervalSince(fix.location.timestamp) < maxAge {
            return
        }
        triggerBackgroundRefreshIfNeeded()
    }

    /// Forces a fresh GPS/network fix immediately (used by Settings' Refresh button).
    func refreshNow() {
        guard isEnabled else { return }
        backgroundRefreshTask?.cancel()
        backgroundRefreshTask = nil
        fix = nil
        Task { _ = await currentFix(forceRefresh: true) }
    }

    /// Non-blocking cached location for a message or voice session being sent.
    ///
    /// Never awaits GPS or reverse geocoding on the send path (which can stall 5–8s indoors or
    /// on airplane Wi-Fi). Returns a fresh cached fix immediately, returns a still-valid (<15m)
    /// cached fix while refreshing asynchronously in the background, or returns nil immediately
    /// while kicking off an async refresh so the Mac's location stands in for this turn.
    func locationForMessage() async -> CantripClientLocation? {
        cachedLocationForMessage()
    }

    func cachedLocationForMessage() -> CantripClientLocation? {
        guard isEnabled else { return nil }
        guard isAuthorized else {
            if authorizationOverrideForTesting == nil {
                state = manager.authorizationStatus == .notDetermined ? .needsPermission : .denied
                if manager.authorizationStatus == .notDetermined {
                    manager.requestWhenInUseAuthorization()
                }
            }
            return nil
        }
        refreshAccuracyAuthorization()
        let effectivePrecise = Self.effectivePrecision(requested: isPrecise, hasFullAccuracy: hasFullAccuracy)
        let cacheLimit = Self.cacheAgeLimit(precise: effectivePrecise)
        let now = nowProvider()
        if let fix, fix.precise == effectivePrecise {
            let age = now.timeIntervalSince(fix.location.timestamp)
            if age < cacheLimit {
                return CantripClientLocation.make(
                    fix.location, label: fix.label, precise: fix.precise, device: Self.deviceName, now: now
                )
            }
            if age < Self.maximumAge {
                triggerBackgroundRefreshIfNeeded()
                return CantripClientLocation.make(
                    fix.location, label: fix.label, precise: fix.precise, device: Self.deviceName, now: now
                )
            }
        }
        triggerBackgroundRefreshIfNeeded()
        return nil
    }

    private func currentFix(forceRefresh: Bool) async -> (location: CLLocation, label: String?, precise: Bool)? {
        let requestedPrecise = isPrecise
        guard isAuthorized else {
            state = manager.authorizationStatus == .notDetermined ? .needsPermission : .denied
            if manager.authorizationStatus == .notDetermined { manager.requestWhenInUseAuthorization() }
            return nil
        }
        refreshAccuracyAuthorization()
        let effectivePrecise = Self.effectivePrecision(requested: requestedPrecise, hasFullAccuracy: hasFullAccuracy)
        let cacheLimit = Self.cacheAgeLimit(precise: effectivePrecise)
        let previousFix = fix
        if !forceRefresh, let previousFix, previousFix.precise == effectivePrecise,
           Date().timeIntervalSince(previousFix.location.timestamp) < cacheLimit {
            return previousFix
        }
        state = .finding
        manager.desiredAccuracy = effectivePrecise ? kCLLocationAccuracyBest : kCLLocationAccuracyKilometer
        guard let location = await oneLocation(timeout: effectivePrecise ? 8 : 5) else {
            // Indoors or during brief GPS loss, fall back to a recent fix still within the Mac's 15-min window
            // rather than dropping back to the Mac's location.
            if let previousFix, previousFix.precise == effectivePrecise,
               Date().timeIntervalSince(previousFix.location.timestamp) < Self.maximumAge {
                let payload = CantripClientLocation.make(previousFix.location, label: previousFix.label,
                                                         precise: previousFix.precise, device: Self.deviceName)
                latestLocation = payload
                state = .found(previousFix.label ?? String(format: "%.2f, %.2f", previousFix.location.coordinate.latitude, previousFix.location.coordinate.longitude))
                return previousFix
            }
            state = .unavailable
            return nil
        }
        let label = await placeName(location)
        let newFix = (location: location, label: label, precise: effectivePrecise)
        if isEnabled, isPrecise == requestedPrecise {
            fix = newFix
            latestLocation = CantripClientLocation.make(location, label: label, precise: effectivePrecise, device: Self.deviceName)
        }
        state = .found(label ?? String(format: "%.2f, %.2f", location.coordinate.latitude, location.coordinate.longitude))
        return newFix
    }

    private func oneLocation(timeout: TimeInterval) async -> CLLocation? {
        request += 1
        let current = request
        let waiterID = UUID()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                if Task.isCancelled {
                    continuation.resume(returning: nil)
                    return
                }
                waiters.append((id: waiterID, continuation: continuation))
                if waiters.count == 1 { manager.requestLocation() }
                Task { [weak self] in
                    try? await Task.sleep(for: .seconds(timeout))
                    guard let self, self.request == current else { return }
                    self.resolveAll(nil)
                }
            }
        } onCancel: {
            Task { @MainActor [weak self] in
                self?.cancelWaiter(id: waiterID)
            }
        }
    }

    private func cancelWaiter(id: UUID) {
        guard let index = waiters.firstIndex(where: { $0.id == id }) else { return }
        let removed = waiters.remove(at: index)
        removed.continuation.resume(returning: nil)
    }

    private func resolveAll(_ location: CLLocation?) {
        let pending = waiters
        waiters = []
        pending.forEach { $0.continuation.resume(returning: location) }
    }

    /// "Mountain View, CA, United States", from Apple's geocoder; nil if it doesn't answer.
    private func placeName(_ location: CLLocation) async -> String? {
        guard let mark = try? await geocoder.reverseGeocodeLocation(location).first else { return nil }
        let parts = [mark.locality ?? mark.subAdministrativeArea, mark.administrativeArea, mark.country].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: ", ")
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        let latest = locations.last
        Task { @MainActor in self.resolveAll(latest) }
    }

    nonisolated func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        Task { @MainActor in self.resolveAll(nil) }
    }

    nonisolated func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        Task { @MainActor in
            guard self.isEnabled else { return }
            let previousFullAccuracy = self.hasFullAccuracy
            self.refreshAccuracyAuthorization()
            if previousFullAccuracy != self.hasFullAccuracy {
                self.fix = nil
            }
            switch manager.authorizationStatus {
            case .notDetermined: self.state = .needsPermission
            case .denied, .restricted: self.state = .denied
            default: if self.fix == nil { _ = await self.currentFix(forceRefresh: false) }
            }
        }
    }
}

/// Reusable Settings section for sharing this device's current location and precision with the paired Mac.
/// Used directly inside Familiar Settings and inside Cantrip's dedicated `SettingsLocationPage`.
struct CantripLocationSettingsSection: View {
    @ObservedObject var remote: CantripRemoteModel
    var appName: String = "Cantrip"
    var showHeader: Bool = true
    var splitStatusSection: Bool = false

    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject private var sharing = CantripLocationSharing.shared
    @AppStorage(CantripLocationSharing.enabledKey) private var enabled = false
    @AppStorage(CantripLocationSharing.preciseKey) private var precise = false

    private var reducedAccuracyActive: Bool {
        enabled && precise && sharing.isAuthorizedForSharing && !sharing.hasFullAccuracy
    }

    private var accuracySummary: String? {
        CantripLocationSharing.accuracySummary(
            for: sharing.latestLocation,
            preciseRequested: precise,
            hasFullAccuracy: sharing.hasFullAccuracy
        )
    }

    private var footerText: String {
        "Off by default. While on, each message and voice session includes this device's current location, rounded to about 1 km unless Precise location is on, and its time zone, so weather, rides, and \"near me\" answers are for where you are. It goes only to \(remote.macName) over your paired connection and isn't saved in memory. While off, weather uses the Mac's location, and \(appName) asks where you are before it looks for food, rides or places near you."
    }

    private var unsupportedMacFooter: String? {
        guard remote.selectedSession != nil, remote.selectedSession?.supportsClientLocation != true else { return nil }
        return "Update Cantrip on \(remote.macName) to use this device's location; until then it uses the Mac's."
    }

    var body: some View {
        Group {
            if splitStatusSection {
                Section {
                    togglesContent
                } footer: {
                    Text(footerText)
                }
                if enabled {
                    Section {
                        statusContent
                    } footer: {
                        if let unsupportedMacFooter {
                            Text(unsupportedMacFooter)
                        }
                    }
                }
            } else {
                Section {
                    togglesContent
                    if enabled {
                        statusContent
                    }
                } header: {
                    if showHeader {
                        Text("Location")
                    }
                } footer: {
                    if let unsupportedMacFooter {
                        Text("\(footerText)\n\n\(unsupportedMacFooter)")
                    } else {
                        Text(footerText)
                    }
                }
            }
        }
        .onAppear { if enabled { sharing.settingsChanged() } }
        .onChange(of: enabled) { _, _ in sharing.settingsChanged() }
        .onChange(of: precise) { _, _ in sharing.settingsChanged() }
        .onChange(of: scenePhase) { _, phase in
            if phase == .active, enabled {
                sharing.settingsChanged()
            }
        }
    }

    @ViewBuilder
    private var togglesContent: some View {
        Toggle(isOn: $enabled) {
            Label("Share location with messages", systemImage: "location")
        }
        .accessibilityIdentifier("settings.location.share")
        Toggle(isOn: $precise) {
            Label("Precise location", systemImage: "scope")
        }
        .disabled(!enabled)
        .accessibilityIdentifier("settings.location.precise")
    }

    @ViewBuilder
    private var statusContent: some View {
        LabeledContent("Current location") {
            Text(SettingsLocationPage.status(sharing.state))
                .multilineTextAlignment(.trailing)
        }
        .accessibilityIdentifier("settings.location.status")

        if let accuracySummary {
            LabeledContent("Accuracy") {
                Text(accuracySummary)
                    .foregroundStyle(reducedAccuracyActive ? .orange : .secondary)
                    .multilineTextAlignment(.trailing)
            }
            .accessibilityIdentifier("settings.location.accuracy")
        }

        if reducedAccuracyActive {
            Text("iOS Precise Location is off for \(appName). Turn it on in iOS Settings to share exact coordinates instead of ~1 km accuracy.")
                .font(.footnote)
                .foregroundStyle(.orange)
                .accessibilityIdentifier("settings.location.reducedAccuracyNote")
        }

        if sharing.state == .denied || reducedAccuracyActive {
            Button("Open Location Settings") { SettingsLocationPage.openSystemSettings() }
                .accessibilityIdentifier("settings.location.openSystemSettings")
        }

        if sharing.state != .denied && sharing.state != .needsPermission {
            Button {
                sharing.refreshNow()
            } label: {
                HStack {
                    Label(sharing.state == .finding ? "Finding location…" : "Refresh location", systemImage: "arrow.clockwise")
                    Spacer()
                    if sharing.state == .finding {
                        ProgressView().controlSize(.small)
                    }
                }
            }
            .disabled(sharing.state == .finding)
            .accessibilityIdentifier("settings.location.refresh")
        }
    }
}

/// Settings › Location.
struct SettingsLocationPage: View {
    @ObservedObject var remote: CantripRemoteModel

    var body: some View {
        Form {
            Section { SettingsScopeLabel.thisDevice() }
            // Cantrip's own window on the Mac: this Mac's location for the panel's prompts.
            SettingsManifestSections(page: "location")
            CantripLocationSettingsSection(
                remote: remote,
                appName: "Cantrip",
                showHeader: false,
                splitStatusSection: true
            )
        }
        .formStyle(.grouped)
        .navigationTitle("Location")
        .navigationBarTitleDisplayMode(.inline)
    }

    static func status(_ state: CantripLocationSharing.State) -> String {
        switch state {
        case .off: return "Off"
        case .needsPermission: return "Allow location access to share it"
        case .denied: return "Location access is off for this app"
        case .finding: return "Finding…"
        case .unavailable: return "Location isn't available right now"
        case .found(let place): return place
        }
    }

    static func openSystemSettings() {
        #if os(iOS)
        if let url = URL(string: UIApplication.openSettingsURLString) { UIApplication.shared.open(url) }
        #else
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_LocationServices") {
            NSWorkspace.shared.open(url)
        }
        #endif
    }
}
