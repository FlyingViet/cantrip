import CryptoKit
import Foundation
import LocalAuthentication
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// One setting's value as the Mac sends it.
enum CantripSettingValue: Codable, Hashable {
    case bool(Bool), int(Int), double(Double), string(String)

    init(from decoder: Decoder) throws {
        let container = try decoder.singleValueContainer()
        if let value = try? container.decode(Bool.self) { self = .bool(value) }
        else if let value = try? container.decode(Int.self) { self = .int(value) }
        else if let value = try? container.decode(Double.self) { self = .double(value) }
        else { self = .string(try container.decode(String.self)) }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.singleValueContainer()
        switch self {
        case .bool(let value): try container.encode(value)
        case .int(let value): try container.encode(value)
        case .double(let value): try container.encode(value)
        case .string(let value): try container.encode(value)
        }
    }

    var bool: Bool? { if case .bool(let value) = self { return value } else { return nil } }
    var string: String? { if case .string(let value) = self { return value } else { return nil } }

    var int: Int? {
        switch self {
        case .int(let value): return value
        case .double(let value) where value == value.rounded(): return Int(value)
        default: return nil
        }
    }

    /// Whole numbers arrive as integers even for decimal settings (1.0 is sent as 1).
    var double: Double? {
        switch self {
        case .int(let value): return Double(value)
        case .double(let value): return value
        default: return nil
        }
    }

    /// The same value for matching, so 1 and 1.0 are equal.
    func matches(_ other: CantripSettingValue) -> Bool {
        if self == other { return true }
        if let lhs = double, let rhs = other.double { return lhs == rhs }
        return false
    }
}

/// `GET /api/v1/settings`: the Mac's own settings as pages of fields, drawn the same way on every
/// client (`SettingsManifestSections`). Keys are the Mac's `cantrip config` names.
struct CantripSettingsManifest: Decodable, Equatable {
    static let adaptivePromptsKey = "adaptivePromptConstruction"

    struct Choice: Decodable, Equatable, Hashable {
        let value: CantripSettingValue
        let label: String
        var disabled: Bool? = nil
    }

    struct Condition: Decodable, Equatable {
        let key: String
        let values: [CantripSettingValue]
    }

    struct Field: Decodable, Equatable, Identifiable {
        enum Kind: String, Decodable {
            case toggle, choice, integer, port, number, text, path, secret, action, info, unknown

            init(from decoder: Decoder) throws {
                self = Kind(rawValue: try decoder.singleValueContainer().decode(String.self)) ?? .unknown
            }
        }

        let key: String
        let type: Kind
        let label: String
        var help: String? = nil
        var value: CantripSettingValue? = nil
        var isSet: Bool? = nil
        var choices: [Choice]? = nil
        var min: Double? = nil
        var max: Double? = nil
        var step: Double? = nil
        var unit: String? = nil
        var format: String? = nil
        var placeholder: String? = nil
        var zeroLabel: String? = nil
        var visibleWhen: Condition? = nil
        var readOnly: Bool? = nil
        var readOnlyReason: String? = nil
        var guarded: Bool? = nil
        var destructive: Bool? = nil
        var confirmation: String? = nil
        var multiline: Bool? = nil
        var maxLength: Int? = nil
        var tone: String? = nil
        /// Only in a cluster: where the value belongs, who it changes, what an approval covers, and
        /// the device whose settings a button opens.
        var scope: String? = nil
        var scopeLabel: String? = nil
        var signed: ClusterSigned? = nil
        var device: String? = nil

        var id: String { key }
        var isReadOnly: Bool { readOnly == true }

        /// The choices to offer: enabled ones, plus the saved one even when it's no longer offered.
        var offeredChoices: [Choice] {
            (choices ?? []).filter { $0.disabled != true || value.map($0.value.matches) == true }
        }

        /// "70%", "30 minutes", "Automatic".
        func display(_ value: CantripSettingValue?) -> String {
            guard let value else { return "" }
            if let match = choices?.first(where: { $0.value.matches(value) }) { return match.label }
            switch type {
            case .number where format == "percent":
                return "\(Int(((value.double ?? 0) * 100).rounded()))%"
            case .port where value.int == 0:
                return zeroLabel ?? "0"
            case .integer, .port:
                let number = value.int.map(String.init) ?? ""
                return unit.map { "\(number) \($0)" } ?? number
            case .toggle:
                return value.bool == true ? "On" : "Off"
            default:
                return value.string ?? ""
            }
        }
    }

    struct Section: Decodable, Equatable, Identifiable {
        let id: String
        let title: String
        var footer: String? = nil
        var link: Bool? = nil
        var summary: String? = nil
        var scopeLabel: String? = nil
        var fields: [Field]
    }

    struct Page: Decodable, Equatable, Identifiable {
        let id: String
        let title: String
        var sections: [Section]
    }

    /// Only in a cluster: which device answered and which one coordinates.
    struct Cluster: Decodable, Equatable {
        let name: String
        let device: String
        let coordinator: String
        let coordinatorName: String
    }

    struct Pending: Decodable, Equatable {
        let id: String
        let keys: [String]
        let summary: String
        let secondsLeft: Int
    }

    let version: Int
    let revision: String
    let mac: String
    var local: Bool? = nil
    var pages: [Page]
    var pending: Pending? = nil
    var cluster: Cluster? = nil

    func page(_ id: String) -> Page? { pages.first { $0.id == id } }

    var fields: [Field] { pages.flatMap { $0.sections.flatMap(\.fields) } }

    func field(_ key: String) -> Field? { fields.first { $0.key == key } }

    /// Shown unless it depends on another field whose value isn't one it waits for.
    func isVisible(_ field: Field) -> Bool {
        guard let condition = field.visibleWhen else { return true }
        guard let value = self.field(condition.key)?.value else { return true }
        return condition.values.contains { $0.matches(value) }
    }

    func visibleFields(_ section: Section) -> [Field] { section.fields.filter(isVisible) }
}

/// What a button on the Mac answered.
struct CantripSettingsActionResult: Decodable, Equatable {
    var title: String? = nil
    var message: String? = nil
    /// Text to copy, shown once (a new endpoint key).
    var copy: String? = nil
    var link: String? = nil
    var qr: Bool? = nil
    /// The Mac's new pairing token after this device replaced it: saved here, then the change is kept.
    var pairingToken: String? = nil
    /// `cluster.challenge`: what a phone's proof has to cover, and the host's own key.
    var nonce: String? = nil
    var host: String? = nil
    /// This phone may approve already.
    var approves: Bool? = nil
    var sealed: ClusterSealedCode? = nil

    var showsSheet: Bool { copy != nil || link != nil }
}

/// A manifest with the action's answer, when there was one.
struct CantripSettingsReply: Decodable {
    let manifest: CantripSettingsManifest
    let result: CantripSettingsActionResult?

    private enum CodingKeys: String, CodingKey { case result }

    init(from decoder: Decoder) throws {
        manifest = try CantripSettingsManifest(from: decoder)
        result = try decoder.container(keyedBy: CodingKeys.self).decodeIfPresent(CantripSettingsActionResult.self, forKey: .result)
    }
}

enum CantripSettingsChange {
    case set([String: CantripSettingValue], revision: String, approvals: [String: ClusterApproval]? = nil)
    case action(String, approval: ClusterApproval? = nil)
    case enroll(ClusterApprover, proof: ClusterPhoneProof.Attestation? = nil)
    case code(name: String, key: String, proof: ClusterPhoneProof.Attestation)
    case keep(String)
    case revert(String)

    var body: Data {
        get throws {
            struct Changes: Encodable { let revision: String; let changes: [String: CantripSettingValue]; let approvals: [String: ClusterApproval]? }
            struct Action: Encodable { let action: String; var approval: ClusterApproval?; var approver: ClusterApprover?; var attestation: ClusterPhoneProof.Attestation?; var name: String?; var key: String? }
            switch self {
            case .set(let changes, let revision, let approvals): return try JSONEncoder().encode(Changes(revision: revision, changes: changes, approvals: approvals))
            case .action(let key, let approval): return try JSONEncoder().encode(Action(action: key, approval: approval))
            case .enroll(let approver, let proof): return try JSONEncoder().encode(Action(action: CantripSettingsManifest.enrollKey, approver: approver, attestation: proof))
            case .code(let name, let key, let proof): return try JSONEncoder().encode(Action(action: "cluster.adoptable.code", attestation: proof, name: name, key: key))
            case .keep(let id): return try JSONEncoder().encode(["keep": id])
            case .revert(let id): return try JSONEncoder().encode(["revert": id])
            }
        }
    }
}

/// The key Cantrip.app hands its own Home window for This Mac (loopback), sent as
/// `X-Cantrip-Local-Key` so the Mac knows the request is its own window rather than a paired
/// device. Only Cantrip.app registers one; it never goes to another Mac.
enum CantripLocalClientKey {
    private static let lock = NSLock()
    nonisolated(unsafe) private static var keys: [String: String] = [:]

    static func register(_ key: String?, for baseURL: String) {
        guard let url = URL(string: baseURL), let origin = origin(url), isLoopback(url) else { return }
        lock.withLock { keys[origin] = key }
    }

    static func key(for url: URL) -> String? {
        guard isLoopback(url), let origin = origin(url) else { return nil }
        return lock.withLock { keys[origin] }
    }

    private static func origin(_ url: URL) -> String? {
        guard let host = url.host?.lowercased() else { return nil }
        return "\(url.scheme?.lowercased() ?? "http")://\(host):\(url.port ?? (url.scheme == "https" ? 443 : 80))"
    }

    private static func isLoopback(_ url: URL) -> Bool {
        ["127.0.0.1", "localhost", "::1"].contains(url.host?.lowercased() ?? "")
    }
}

/// The Mac's settings for every Settings page: loaded once when Settings opens, reloaded when the
/// Mac's settings revision moves (another device changed one) or the Mac in use changes.
@MainActor
final class CantripSettingsStore: ObservableObject {
    @Published private(set) var manifest: CantripSettingsManifest?
    /// The Mac answers 404: it's from before the settings manifest.
    @Published private(set) var unsupported = false
    @Published private(set) var isLoading = false
    @Published private(set) var savingKeys: Set<String> = []
    /// Why the last load or change didn't work, by key (nil key: the whole manifest).
    @Published var errors: [String: String] = [:]
    /// What a button said back, under it.
    @Published var notes: [String: String] = [:]
    @Published var loadError: String?
    @Published var shownResult: ShownResult?
    /// When the waiting change undoes itself, by this device's clock.
    @Published private(set) var pendingDeadline: Date?

    struct ShownResult: Identifiable, Equatable {
        let id = UUID()
        let label: String
        let result: CantripSettingsActionResult
    }

    /// A change to the cluster waiting for this device's approval, in its sheet.
    @Published var approving: PendingApproval?

    struct PendingApproval: Identifiable, Equatable {
        let field: CantripSettingsManifest.Field
        let signed: ClusterSigned
        var value: CantripSettingValue? = nil
        var id: String { field.key }
    }

    /// Another device in the cluster whose own settings these are (`?device=`); nil for the paired one.
    let device: String?
    let approvalKey: ClusterApprovalKey
    var proof = ClusterPhoneProof()

    init(device: String? = nil, approvalKey: ClusterApprovalKey? = nil) {
        self.device = device
        self.approvalKey = approvalKey ?? ClusterApprovalKey()
    }

    private(set) var remote: CantripRemoteModel?
    private var loadedFor: UUID?
    private var loadGeneration = 0

    /// Settings' Mac connection; set when Settings opens.
    func attach(_ remote: CantripRemoteModel) {
        self.remote = remote
    }

    func load(force: Bool = false) async {
        if loadedFor != remote?.usageIdentity || remote?.isConfigured != true {
            loadedFor = nil
            manifest = nil
            pendingDeadline = nil
            unsupported = false
            loadError = nil
            errors.removeAll()
            notes.removeAll()
        }
        guard let remote, remote.isConfigured else { return }
        let identity = remote.usageIdentity
        if !force, loadedFor == identity, manifest != nil { return }
        loadGeneration += 1
        let generation = loadGeneration
        isLoading = true
        defer { if generation == loadGeneration { isLoading = false } }
        do {
            let loaded = try await remote.settingsManifest(device: device)
            guard generation == loadGeneration, identity == remote.usageIdentity else { return }
            apply(loaded)
            loadedFor = identity
        } catch CantripRemoteError.settingsUnsupported {
            guard generation == loadGeneration, identity == remote.usageIdentity else { return }
            manifest = nil
            loadedFor = identity
            unsupported = true
            loadError = nil
        } catch is CancellationError {
        } catch {
            guard generation == loadGeneration, identity == remote.usageIdentity else { return }
            unsupported = false
            loadError = error.localizedDescription
        }
    }

    /// Another device (or the Mac) changed a setting, or the Mac in use changed.
    func refresh(revision: String?, reconnected: Bool = false) async {
        guard let remote else { return }
        if loadedFor != remote.usageIdentity || reconnected || (revision != nil && revision != manifest?.revision) {
            await load(force: true)
        }
    }

    func set(_ field: CantripSettingsManifest.Field, _ value: CantripSettingValue, approval: ClusterApproval? = nil) async {
        guard let remote, remote.isConfigured, let manifest, loadedFor == remote.usageIdentity,
              manifest.field(field.key) == field, manifest.isVisible(field), !field.isReadOnly else {
            errors[field.key] = "This setting changed or is unavailable. Refresh Settings and try again."
            return
        }
        guard !savingKeys.contains(field.key) else { return }
        let identity = remote.usageIdentity
        if field.type != .secret, let current = field.value, current.matches(value) { return }
        if let signed = field.signed, signed.byHost != true, approval == nil {
            approving = PendingApproval(field: field, signed: signed, value: value)
            return
        }
        errors[field.key] = nil
        savingKeys.insert(field.key)
        defer { savingKeys.remove(field.key) }
        let reply = await remote.updateSettings(
            .set([field.key: value], revision: manifest.revision, approvals: approval.map { [field.key: $0] }), device: device)
        guard identity == remote.usageIdentity else { return }
        if let reply {
            apply(reply.manifest)
            if field.type == .toggle, reply.manifest.field(field.key)?.value != value {
                errors[field.key] = "The Mac didn’t confirm this change. Check the setting and try again."
            }
        } else {
            errors[field.key] = remote.lastSettingsError ?? "Not saved."
            // A stale revision (another device saved first): show what the Mac has now.
            await load(force: true)
        }
    }

    /// Signs what the sheet showed, with this device's key or (in the host's own window) the host's,
    /// and sends it. Says why when it didn't go through.
    func approve(_ pending: PendingApproval, code: String) async -> String? {
        guard let remote else { return "Not connected." }
        let field = pending.field, signed = pending.signed
        do {
            if field.key == CantripSettingsManifest.enrollKey {
                let name = Self.deviceName, change: CantripSettingsChange
                // An older host has no challenge, and this device may not be able to prove itself: then it waits for the owner there.
                if proof.isAvailable(), let challenge = await challenge() {
                    let (me, text) = try await approvalKey.enroll(name: name, reason: "Use this device to approve") { try ClusterPhoneProof.enrollText(challenge, $0) }
                    change = .enroll(me, proof: try await proof.attest(text, challenge))
                } else {
                    change = .enroll(try approvalKey.approver(name: name) ?? approvalKey.create(name: name))
                }
                guard let reply = await remote.updateSettings(change) else { return remote.lastSettingsError ?? "That didn't work." }
                apply(reply.manifest)
                notes[field.key] = nil
                if reply.result?.approves == true { (done, enrolled) = (reply.result?.message, nil) } else { enrolled = reply.result?.message }
                return nil
            }
            let approval = signed.byHost == true ? ClusterApproval(code: code)
                : try await approvalKey.approve(signed, code: code, value: pending.value, reason: field.label.replacingOccurrences(of: "…", with: ""))
            if let value = pending.value {
                await set(field, value, approval: approval)
                return errors.removeValue(forKey: field.key)
            }
            guard let reply = await remote.updateSettings(.action(field.key, approval: approval)) else {
                let reason = remote.lastSettingsError ?? "That didn't work."
                await load(force: true)
                return reason
            }
            apply(reply.manifest)
            done = reply.result?.message
            if signed.adopt == true { ClusterAdoptionCode.keep(nil) }
            return nil
        } catch is CancellationError {
            return "Not confirmed, so nothing changed."
        } catch let error as LAError where [.userCancel, .systemCancel, .appCancel].contains(error.code) {
            return "Not confirmed, so nothing changed."
        } catch {
            return error.localizedDescription
        }
    }

    private func challenge() async -> ClusterPhoneProof.Challenge? {
        guard let result = await remote?.updateSettings(.action("cluster.challenge"))?.result, let nonce = result.nonce, let host = result.host else { return nil }
        return .init(nonce: nonce, host: host)
    }

    /// *Get This Device Adopted* from here: Face ID, then the code, sealed by that device for this request alone.
    func adoptionCode() async throws -> ClusterAdoptionCode {
        let failed = { [weak self] in ServerConfigurationError(message: self?.remote?.lastSettingsError ?? "That didn't work.") }
        guard let remote else { throw ServerConfigurationError(message: "Not connected.") }
        try await proof.confirm("Show the code that adds this device to your others")
        guard let challenge = await challenge() else { throw failed() }
        let key = P256.KeyAgreement.PrivateKey(), name = Self.deviceName, shown = key.publicKey.x963Representation.base64EncodedString()
        let text = try ClusterPhoneProof.codeText(challenge, name: name, key: shown)
        guard let reply = await remote.updateSettings(.code(name: name, key: shown, proof: try await proof.attest(text, challenge))) else { throw failed() }
        apply(reply.manifest)
        guard let sealed = reply.result?.sealed else { throw failed() }
        let code = try sealed.open(text: text, with: key, host: challenge.host)
        ClusterAdoptionCode.keep(code)
        return code
    }

    /// The device whose code is on screen, in its sheet.
    @Published var showingCode: PendingApproval?

    /// What the last approval did, shown at the top of Devices until the next one.
    @Published var done: String?
    /// How to finish setting this device up, until it can approve.
    @Published var enrolled: String?

    static var deviceName: String {
        #if os(macOS)
        Host.current().localizedName ?? "Mac"
        #else
        UIDevice.current.name
        #endif
    }

    func run(_ field: CantripSettingsManifest.Field) async {
        guard let remote else { return }
        if let signed = field.signed {
            done = nil
            let pending = PendingApproval(field: field, signed: signed)
            if signed.kind == "code" { showingCode = pending } else { approving = pending }
            return
        }
        errors[field.key] = nil
        notes[field.key] = nil
        savingKeys.insert(field.key)
        defer { savingKeys.remove(field.key) }
        guard let reply = await remote.updateSettings(.action(field.key), device: device) else {
            errors[field.key] = remote.lastSettingsError ?? "That didn't work."
            return
        }
        apply(reply.manifest)
        guard var result = reply.result else { return }
        if let token = result.pairingToken, let pending = reply.manifest.pending {
            result.pairingToken = nil
            if let kept = await remote.adoptReplacedPairingToken(token, keep: pending.id) {
                apply(kept)
            } else {
                errors[field.key] = "This device couldn't reconnect with the new token, so the Mac will put the old one back within a minute."
            }
        }
        if result.showsSheet {
            shownResult = ShownResult(label: field.label, result: result)
        } else if let message = result.message, !message.isEmpty {
            notes[field.key] = message
        }
    }

    static let findKey = "cluster.find"

    /// One quiet look for devices to adopt. The host answers at once and what it finds arrives with its next
    /// revision. False when this device can't look from here (over Tailscale, say); the button says why.
    func look() async -> Bool {
        guard let remote, remote.isConfigured, device == nil else { return false }
        if remote.isMutating { return true }
        return await remote.updateSettings(.action("cluster.look")) != nil
    }

    func keep() async {
        guard let remote, let pending = manifest?.pending else { return }
        if let reply = await remote.updateSettings(.keep(pending.id), device: device) {
            apply(reply.manifest)
        } else {
            loadError = remote.lastSettingsError
            await load(force: true)
        }
    }

    func undo() async {
        guard let remote, let pending = manifest?.pending else { return }
        if let reply = await remote.updateSettings(.revert(pending.id), device: device) { apply(reply.manifest) }
        else { await load(force: true) }
    }

    private func apply(_ manifest: CantripSettingsManifest) {
        // A GET started before a confirmed write must not roll its value back.
        loadGeneration += 1
        isLoading = false
        unsupported = false
        loadError = nil
        let me = manifest.cluster == nil ? nil : approvalKey.approver(name: "")?.id
        self.manifest = manifest.forPhone(proves: proof.isAvailable()).forApprover(me, available: ClusterApprovalKey.isAvailable)
        if let me, manifest.field("cluster.approver.\(me)") != nil { enrolled = nil }
        pendingDeadline = manifest.pending.map { Date().addingTimeInterval(TimeInterval($0.secondsLeft)) }
    }
}

private struct CantripSettingsStoreKey: EnvironmentKey {
    static let defaultValue: CantripSettingsStore? = nil
}

extension EnvironmentValues {
    /// The Mac's settings while Settings is open; pages draw their part with `SettingsManifestSections`.
    var cantripSettings: CantripSettingsStore? {
        get { self[CantripSettingsStoreKey.self] }
        set { self[CantripSettingsStoreKey.self] = newValue }
    }
}
