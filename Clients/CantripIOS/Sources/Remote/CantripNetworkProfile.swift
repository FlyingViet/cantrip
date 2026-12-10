import Foundation
import Network

/// Snapshot of the device's current network path, used to adapt timeouts, socket pooling,
/// silent GET retries, and transient poll-blip tolerance for weak cellular / DERP links.
struct CantripNetworkProfile: Equatable, Sendable {
    let isSatisfied: Bool
    let isExpensive: Bool
    let isConstrained: Bool
    let isCellular: Bool
    /// Monotonically increases whenever connectivity status or active interface characteristics change.
    let interfaceGeneration: Int

    static let normal = CantripNetworkProfile(
        isSatisfied: true,
        isExpensive: false,
        isConstrained: false,
        isCellular: false,
        interfaceGeneration: 0
    )

    static let cellular = CantripNetworkProfile(
        isSatisfied: true,
        isExpensive: true,
        isConstrained: false,
        isCellular: true,
        interfaceGeneration: 1
    )

    static let offline = CantripNetworkProfile(
        isSatisfied: false,
        isExpensive: false,
        isConstrained: false,
        isCellular: false,
        interfaceGeneration: 1
    )

    /// True on cellular, Low Data Mode, or personal-hotspot links where DERP/TLS handshakes
    /// and weak-signal blips need wider deadlines and higher blip tolerance.
    var usesWeakSignalTuning: Bool {
        isCellular || isExpensive || isConstrained
    }

    var limits: CantripNetworkLimits {
        usesWeakSignalTuning ? .cellular : .normal
    }

    /// Number of consecutive transient route failures to absorb silently while cached content
    /// or Saved copy is on screen before flashing "Can't reach Cantrip".
    func pollBlipTolerance(showsSavedCopy: Bool) -> Int {
        if usesWeakSignalTuning { return 2 }
        return showsSavedCopy ? 1 : 0
    }
}

struct CantripNetworkLimits: Equatable, Sendable {
    let probeStall: TimeInterval
    let probeTotal: TimeInterval
    let readStall: TimeInterval
    let readTotal: TimeInterval
    let contentStall: TimeInterval
    let contentTotal: TimeInterval
    let writeStall: TimeInterval
    let writeTotal: TimeInterval
    let lanDirectConnect: TimeInterval
    let lanDirectRead: TimeInterval

    /// Standard Wi-Fi / LAN / loopback deadlines.
    static let normal = CantripNetworkLimits(
        probeStall: 3,
        probeTotal: 4,
        readStall: 8,
        readTotal: 20,
        contentStall: 20,
        contentTotal: 300,
        writeStall: 12,
        writeTotal: 120,
        lanDirectConnect: 3,
        lanDirectRead: 3
    )

    /// Wider deadlines for cellular / DERP / constrained paths where cold TLS + WireGuard
    /// handshakes routinely exceed 3–8 seconds.
    static let cellular = CantripNetworkLimits(
        probeStall: 8,
        probeTotal: 12,
        readStall: 15,
        readTotal: 40,
        contentStall: 30,
        contentTotal: 300,
        writeStall: 20,
        writeTotal: 120,
        lanDirectConnect: 8,
        lanDirectRead: 10
    )
}

/// Observes `NWPathMonitor` to detect cellular/constrained paths, interface switches, and
/// connectivity recovery so `CantripRemoteModel` and `CantripRemoteAPI` react immediately.
final class CantripNetworkMonitor: @unchecked Sendable {
    static let shared = CantripNetworkMonitor()

    typealias Observer = @MainActor (_ old: CantripNetworkProfile, _ new: CantripNetworkProfile) -> Void

    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.cantrip.network-monitor", qos: .utility)
    private var monitor: NWPathMonitor?
    private var profile: CantripNetworkProfile = .normal
    private var overrideProfile: CantripNetworkProfile?
    private var lastSignature: PathSignature?
    private var observers: [UUID: Observer] = [:]

    private struct PathSignature: Equatable {
        let isSatisfied: Bool
        let isExpensive: Bool
        let isConstrained: Bool
        let isCellular: Bool
        let isWifi: Bool
        let isWired: Bool
    }

    init(startMonitoring: Bool = true) {
        if startMonitoring {
            start()
        }
    }

    var currentProfile: CantripNetworkProfile {
        lock.lock()
        defer { lock.unlock() }
        return overrideProfile ?? profile
    }

    func start() {
        lock.lock()
        guard monitor == nil else {
            lock.unlock()
            return
        }
        let pathMonitor = NWPathMonitor()
        monitor = pathMonitor
        lock.unlock()

        pathMonitor.pathUpdateHandler = { [weak self] path in
            self?.handlePath(path)
        }
        pathMonitor.start(queue: queue)
    }

    func stop() {
        lock.lock()
        let pathMonitor = monitor
        monitor = nil
        lock.unlock()
        pathMonitor?.cancel()
    }

    @discardableResult
    func addObserver(_ observer: @escaping Observer) -> UUID {
        let id = UUID()
        lock.lock()
        observers[id] = observer
        lock.unlock()
        return id
    }

    func removeObserver(_ id: UUID) {
        lock.lock()
        observers.removeValue(forKey: id)
        lock.unlock()
    }

    /// Test hook: sets or clears an explicit network profile and notifies observers of the transition.
    func setProfileOverride(_ newProfile: CantripNetworkProfile?) {
        lock.lock()
        let old = overrideProfile ?? profile
        overrideProfile = newProfile
        let effective = overrideProfile ?? profile
        let currentObservers = Array(observers.values)
        lock.unlock()

        guard old != effective else { return }
        notify(currentObservers, old: old, new: effective)
    }

    /// Test helper: injects a synthetic path transition directly without overriding future updates.
    func simulateTransition(to newProfile: CantripNetworkProfile) {
        lock.lock()
        let old = overrideProfile ?? profile
        let bumped = CantripNetworkProfile(
            isSatisfied: newProfile.isSatisfied,
            isExpensive: newProfile.isExpensive,
            isConstrained: newProfile.isConstrained,
            isCellular: newProfile.isCellular,
            interfaceGeneration: max(newProfile.interfaceGeneration, old.interfaceGeneration + 1)
        )
        profile = bumped
        overrideProfile = nil
        let currentObservers = Array(observers.values)
        lock.unlock()

        notify(currentObservers, old: old, new: bumped)
    }

    private func handlePath(_ path: NWPath) {
        let isSatisfied = path.status == .satisfied
        let isCellular = path.usesInterfaceType(.cellular)
        let signature = PathSignature(
            isSatisfied: isSatisfied,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            isCellular: isCellular,
            isWifi: path.usesInterfaceType(.wifi),
            isWired: path.usesInterfaceType(.wiredEthernet)
        )

        lock.lock()
        guard lastSignature != signature else {
            lock.unlock()
            return
        }
        let old = overrideProfile ?? profile
        let nextGeneration = lastSignature == nil ? profile.interfaceGeneration : profile.interfaceGeneration + 1
        lastSignature = signature
        let updated = CantripNetworkProfile(
            isSatisfied: isSatisfied,
            isExpensive: path.isExpensive,
            isConstrained: path.isConstrained,
            isCellular: isCellular,
            interfaceGeneration: nextGeneration
        )
        profile = updated
        let shouldNotify = overrideProfile == nil && old != updated
        let currentObservers = shouldNotify ? Array(observers.values) : []
        lock.unlock()

        if shouldNotify {
            notify(currentObservers, old: old, new: updated)
        }
    }

    private func notify(_ observers: [Observer], old: CantripNetworkProfile, new: CantripNetworkProfile) {
        guard !observers.isEmpty else { return }
        Task { @MainActor in
            for observer in observers {
                observer(old, new)
            }
        }
    }
}
