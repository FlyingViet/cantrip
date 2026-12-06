import Foundation
import SwiftUI

/// Host-synced mascot profile, dynamic pack catalog, and sprite frame cache shared by
/// Cantrip iOS, Cantrip Gateway Mac, Cantrip Home Window, and Cantrip Familiar.
///
/// Observes `/api/v1/sessions` (`mascotProfile`, `mascotCatalogRevision`), fetches dynamic packs
/// from `/api/v1/mascots` without requiring app reinstalls, and pushes name/look edits and
/// new mascot generations directly to the paired Mac host so every client & Apple Watch stays in sync.
@MainActor
final class CantripHostMascotStore: ObservableObject {
    @Published private(set) var profile: CantripHostMascotProfile = .defaultProfile
    @Published private(set) var catalog: [CantripHostMascotSummary] = [.lumaSummary]
    @Published private(set) var activeSprite: CantripDecodedSpriteMascot?
    @Published private(set) var isGenerating = false
    @Published private(set) var error: String?

    var fetchCatalog: (() async throws -> CantripHostMascotCatalog)?
    var fetchPack: ((_ id: String, _ revision: String) async throws -> CantripHostMascotPackPayload)?
    var pushProfile: ((_ name: String?, _ activeMascotID: String?) async throws -> CantripHostMascotCatalog)?
    var generatePack: ((_ prompt: String, _ title: String?, _ activate: Bool) async throws -> CantripHostMascotGenerateResponse)?
    var deletePack: ((_ id: String) async throws -> CantripHostMascotCatalog)?

    private var catalogRevision: String?
    private var profileRevision: String?
    private var generation = 0
    private var catalogTask: Task<Void, Never>?
    private var packTask: Task<Void, Never>?
    private var retryAfter = Date.distantPast
    private var spriteCache: [String: CantripDecodedSpriteMascot] = [:]
    private let defaults: UserDefaults

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    var activePackSummary: CantripHostMascotSummary? {
        catalog.first(where: { $0.id == profile.activeMascotID })
    }

    /// Custom packs installed or generated on the Mac host (excluding built-ins & legacy personal).
    var dynamicPacks: [CantripHostMascotSummary] {
        catalog.filter { !$0.builtIn && $0.id != "personal" }
    }

    /// True when the active host mascot is a dynamic host-installed pack or Concept C "luma".
    var usesDynamicRenderer: Bool {
        guard let summary = activePackSummary else { return false }
        if summary.id == "personal" { return false }
        return summary.isDynamicVector || summary.isSprite
    }

    func reset() {
        generation += 1
        catalogTask?.cancel()
        catalogTask = nil
        packTask?.cancel()
        packTask = nil
        catalogRevision = nil
        profileRevision = nil
        activeSprite = nil
        spriteCache.removeAll()
        error = nil
        retryAfter = .distantPast
    }

    /// Called on every `/api/v1/sessions` poll to keep mascot name & active pack hot-synced with the Mac host.
    func observe(profile incomingProfile: CantripHostMascotProfile?, catalogRevision incomingRev: String?) {
        if let incomingProfile, incomingProfile.revision != profileRevision {
            applyHostProfile(incomingProfile)
        }
        guard let incomingRev, !incomingRev.isEmpty else { return }
        guard incomingRev != catalogRevision || catalog.count <= 1 else { return }
        guard catalogTask == nil, Date() >= retryAfter, let fetchCatalog else { return }

        let gen = generation
        catalogTask = Task { [weak self] in
            do {
                let snapshot = try await fetchCatalog()
                try Task.checkCancellation()
                guard let self, self.generation == gen else { return }
                self.applyCatalog(snapshot)
                self.catalogTask = nil
            } catch is CancellationError {
                guard let self, self.generation == gen else { return }
                self.catalogTask = nil
            } catch {
                guard let self, self.generation == gen else { return }
                self.retryAfter = Date().addingTimeInterval(20)
                self.catalogTask = nil
            }
        }
    }

    func refreshNow() async {
        guard let fetchCatalog else { return }
        do {
            let snapshot = try await fetchCatalog()
            applyCatalog(snapshot)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Pushes a renamed mascot to the Mac host so all gateways, remote clients, and Apple Watch sync it.
    func syncNameToHost(_ rawName: String) {
        let sanitized = CantripHostMascotProfile.sanitizeName(rawName)
        let stored = sanitized == CantripMascotName.defaultName ? "" : sanitized
        defaults.set(stored, forKey: CantripMascotName.storageKey)
        if profile.name != sanitized {
            profile = CantripHostMascotProfile(
                name: sanitized,
                activeMascotID: profile.activeMascotID,
                updatedAt: Date().timeIntervalSince1970,
                revision: profile.revision
            )
        }
        guard let pushProfile else { return }
        Task { [weak self] in
            do {
                let updated = try await pushProfile(sanitized, nil)
                await MainActor.run {
                    self?.applyCatalog(updated)
                    self?.error = nil
                }
            } catch {
                await MainActor.run {
                    self?.error = "Could not sync name to Mac: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Selects a built-in look, "personal", or any dynamic host mascot pack and syncs it to the Mac host.
    func selectMascotOnHost(_ id: String) {
        applyLocalSelection(for: id)
        profile = CantripHostMascotProfile(
            name: profile.name,
            activeMascotID: id,
            updatedAt: Date().timeIntervalSince1970,
            revision: profile.revision
        )
        loadActivePackIfNeeded()
        guard let pushProfile else { return }
        Task { [weak self] in
            do {
                let updated = try await pushProfile(nil, id)
                await MainActor.run {
                    self?.applyCatalog(updated)
                    self?.error = nil
                }
            } catch {
                await MainActor.run {
                    self?.error = "Could not sync mascot to Mac: \(error.localizedDescription)"
                }
            }
        }
    }

    /// Generates and installs a brand-new dynamic mascot on the Mac host without reinstalling any app.
    @discardableResult
    func generateMascotOnHost(prompt: String, title: String? = nil, activate: Bool = true) async -> CantripHostMascotSummary? {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let generatePack else { return nil }
        isGenerating = true
        error = nil
        defer { isGenerating = false }
        do {
            let response = try await generatePack(cleaned, title, activate)
            applyCatalog(response.catalog)
            return response.pack
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    func deleteMascotOnHost(_ id: String) async {
        guard let deletePack else { return }
        do {
            let updated = try await deletePack(id)
            spriteCache.removeValue(forKey: id)
            applyCatalog(updated)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    // MARK: - Internal Sync Helpers

    private func applyCatalog(_ snapshot: CantripHostMascotCatalog) {
        catalogRevision = snapshot.catalogRevision
        catalog = snapshot.packs.isEmpty ? [.lumaSummary] : snapshot.packs
        applyHostProfile(snapshot.profile)
        loadActivePackIfNeeded()
    }

    private func applyHostProfile(_ incoming: CantripHostMascotProfile) {
        profile = incoming
        profileRevision = incoming.revision

        // Sync canonical name from Mac host into local @AppStorage key so every view updates immediately.
        let display = CantripHostMascotProfile.sanitizeName(incoming.name)
        let expectedStored = display == CantripMascotName.defaultName ? "" : display
        let currentStored = defaults.string(forKey: CantripMascotName.storageKey) ?? ""
        if currentStored != expectedStored {
            defaults.set(expectedStored, forKey: CantripMascotName.storageKey)
        }

        applyLocalSelection(for: incoming.activeMascotID)
        loadActivePackIfNeeded()
    }

    private func applyLocalSelection(for activeID: String) {
        if activeID == "personal" {
            if defaults.object(forKey: CantripPrivateMascot.enabledKey) as? Bool != true {
                defaults.set(true, forKey: CantripPrivateMascot.enabledKey)
            }
        } else {
            if defaults.object(forKey: CantripPrivateMascot.enabledKey) as? Bool != false {
                defaults.set(false, forKey: CantripPrivateMascot.enabledKey)
            }
            if let outfit = CantripMascotOutfit(rawValue: activeID),
               defaults.string(forKey: CantripMascotOutfit.storageKey) != outfit.rawValue {
                defaults.set(outfit.rawValue, forKey: CantripMascotOutfit.storageKey)
            }
        }
    }

    private func loadActivePackIfNeeded() {
        guard let summary = activePackSummary, summary.isSprite, summary.id != "personal" else {
            activeSprite = nil
            return
        }
        if let cached = spriteCache[summary.id], cached.revision == summary.revision {
            activeSprite = cached
            return
        }
        guard let fetchPack else { return }
        packTask?.cancel()
        let gen = generation
        let id = summary.id
        let rev = summary.revision
        packTask = Task { [weak self] in
            do {
                let payload = try await fetchPack(id, rev)
                try Task.checkCancellation()
                guard let self, self.generation == gen else { return }
                if let decoded = CantripDecodedSpriteMascot(payload: payload) {
                    self.spriteCache[id] = decoded
                    if self.profile.activeMascotID == id {
                        self.activeSprite = decoded
                    }
                }
            } catch {
                // Keep vector/built-in fallback until next poll
            }
        }
    }
}

extension EnvironmentValues {
    @Entry var cantripHostMascot: CantripHostMascotStore?
}

private struct CantripHostMascotEnvironment: ViewModifier {
    @ObservedObject var store: CantripHostMascotStore

    func body(content: Content) -> some View {
        content.environment(\.cantripHostMascot, store)
    }
}

extension View {
    func cantripHostMascot(_ store: CantripHostMascotStore) -> some View {
        modifier(CantripHostMascotEnvironment(store: store))
    }
}
