import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers

/// Host-synced mascot profile, dynamic pack catalog, and sprite frame cache shared by
/// Cantrip iOS, Cantrip Gateway Mac, Cantrip Home Window, and Cantrip Familiar.
///
/// Observes `/api/v1/sessions` (`mascotProfile`, `mascotCatalogRevision`), fetches dynamic packs
/// from `/api/v1/mascots` without requiring app reinstalls, and pushes name/look edits,
/// bespoke AI mascot generations, and custom image imports directly to the paired Mac host
/// so every client & Apple Watch stays in sync.
@MainActor
final class CantripHostMascotStore: ObservableObject {
    @Published private(set) var profile: CantripHostMascotProfile = .defaultProfile
    @Published private(set) var catalog: [CantripHostMascotSummary] = [.lumaSummary]
    @Published private(set) var activeSprite: CantripDecodedSpriteMascot?
    @Published private(set) var spritesByID: [String: CantripDecodedSpriteMascot] = [:]
    @Published private(set) var isGenerating = false
    @Published private(set) var isImporting = false
    @Published private(set) var lastGenerationInfo: String?
    @Published private(set) var error: String?

    var fetchCatalog: (() async throws -> CantripHostMascotCatalog)?
    var fetchPack: ((_ id: String, _ revision: String) async throws -> CantripHostMascotPackPayload)?
    var pushProfile: ((_ name: String?, _ activeMascotID: String?) async throws -> CantripHostMascotCatalog)?
    var generatePack: ((_ prompt: String, _ title: String?, _ style: CantripHostMascotStyle, _ mode: String, _ activate: Bool) async throws -> CantripHostMascotGenerateResponse)?
    var importPack: ((_ imageData: Data, _ title: String, _ removeBackground: Bool, _ activate: Bool) async throws -> CantripHostMascotImportResponse)?
    var deletePack: ((_ id: String) async throws -> CantripHostMascotCatalog)?

    private var catalogRevision: String?
    private var profileRevision: String?
    private var generation = 0
    private var catalogTask: Task<Void, Never>?
    private var packTask: Task<Void, Never>?
    private var previewTasks: [String: Task<Void, Never>] = [:]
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
        for task in previewTasks.values { task.cancel() }
        previewTasks.removeAll()
        catalogRevision = nil
        profileRevision = nil
        activeSprite = nil
        spritesByID.removeAll()
        spriteCache.removeAll()
        lastGenerationInfo = nil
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

    /// Generates and installs a brand-new bespoke mascot on the Mac host without reinstalling any app.
    @discardableResult
    func generateMascotOnHost(
        prompt: String,
        title: String? = nil,
        style: CantripHostMascotStyle = .auto,
        mode: String = "ai",
        activate: Bool = true
    ) async -> CantripHostMascotSummary? {
        let cleaned = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleaned.isEmpty, let generatePack else { return nil }
        isGenerating = true
        error = nil
        lastGenerationInfo = nil
        defer { isGenerating = false }
        do {
            let response = try await generatePack(cleaned, title, style, mode, activate)
            applyCatalog(response.catalog)
            if response.pack.isSprite {
                await ensureSpriteLoaded(for: response.pack)
            }
            if response.generator == "llm-svg" {
                let stateCount = max(1, response.pack.availableStates.count)
                lastGenerationInfo = "Created \(response.pack.title) with \(stateCount) animated expressions."
            } else if let fallback = response.fallbackReason, !fallback.isEmpty {
                lastGenerationInfo = "Created \(response.pack.title) (used instant vector fallback)."
            } else {
                lastGenerationInfo = "Created \(response.pack.title)."
            }
            return response.pack
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Resizes & uploads a user-selected image to `/api/v1/mascots/import` (with optional macOS Vision
    /// background removal) so any custom artwork hot-loads across all clients & Apple Watch.
    @discardableResult
    func importMascotOnHost(
        imageData: Data,
        title: String,
        removeBackground: Bool = true,
        activate: Bool = true
    ) async -> CantripHostMascotSummary? {
        guard !imageData.isEmpty, let importPack else { return nil }
        isImporting = true
        error = nil
        lastGenerationInfo = nil
        defer { isImporting = false }
        do {
            let prepared = Self.prepareUploadImage(imageData, maxDimension: 1024) ?? imageData
            let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
            let response = try await importPack(
                prepared,
                cleanedTitle.isEmpty ? "Custom Mascot" : cleanedTitle,
                removeBackground,
                activate
            )
            applyCatalog(response.catalog)
            if response.pack.isSprite {
                await ensureSpriteLoaded(for: response.pack)
            }
            lastGenerationInfo = response.removedBackground
                ? "Imported \(response.pack.title) with background removed."
                : "Imported \(response.pack.title)."
            return response.pack
        } catch {
            self.error = error.localizedDescription
            return nil
        }
    }

    /// Downscales huge camera photos (e.g. 12 MP HEIC/JPEG) to <= 1024px PNG before base64 upload
    /// so custom mascot imports stay fast and well below the host's request limit.
    static func prepareUploadImage(_ data: Data, maxDimension: Int = 1024) -> Data? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let w = props[kCGImagePropertyPixelWidth] as? Int,
              let h = props[kCGImagePropertyPixelHeight] as? Int else {
            return nil
        }
        if max(w, h) <= maxDimension && data.count <= 2_500_000 {
            return data
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return nil
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(dest, thumb, nil)
        guard CGImageDestinationFinalize(dest) else { return nil }
        return out as Data
    }

    func deleteMascotOnHost(_ id: String) async {
        guard let deletePack else { return }
        do {
            let updated = try await deletePack(id)
            spriteCache.removeValue(forKey: id)
            spritesByID.removeValue(forKey: id)
            previewTasks.removeValue(forKey: id)?.cancel()
            applyCatalog(updated)
            error = nil
        } catch {
            self.error = error.localizedDescription
        }
    }

    /// Hydrates and caches a single sprite pack cleanly (deduplicating concurrent downloads for the same ID).
    func ensureSpriteLoaded(for pack: CantripHostMascotSummary) async {
        guard pack.isSprite, pack.id != "personal", let fetchPack else { return }
        if let cached = spriteCache[pack.id], cached.revision == pack.revision {
            if spritesByID[pack.id] !== cached { spritesByID[pack.id] = cached }
            if profile.activeMascotID == pack.id, activeSprite !== cached { activeSprite = cached }
            return
        }
        if let existing = previewTasks[pack.id] {
            await existing.value
            return
        }
        let gen = generation
        let id = pack.id
        let rev = pack.revision
        let task = Task { [weak self] in
            defer { self?.previewTasks.removeValue(forKey: id) }
            do {
                let payload = try await fetchPack(id, rev)
                try Task.checkCancellation()
                guard let self, self.generation == gen else { return }
                if let decoded = CantripDecodedSpriteMascot(payload: payload) {
                    self.spriteCache[id] = decoded
                    self.spritesByID[id] = decoded
                    if self.profile.activeMascotID == id {
                        self.activeSprite = decoded
                    }
                }
            } catch {}
        }
        previewTasks[id] = task
        await task.value
    }

    /// Hydrates sprite thumbnails for all custom `kind == "sprite"` packs shown in customization.
    func preloadSpritePreviews() {
        for pack in dynamicPacks where pack.isSprite {
            if let cached = spriteCache[pack.id], cached.revision == pack.revision {
                if spritesByID[pack.id] !== cached { spritesByID[pack.id] = cached }
                continue
            }
            guard previewTasks[pack.id] == nil else { continue }
            Task { [weak self] in
                await self?.ensureSpriteLoaded(for: pack)
            }
        }
    }

    // MARK: - Internal Sync Helpers

    private func applyCatalog(_ snapshot: CantripHostMascotCatalog) {
        catalogRevision = snapshot.catalogRevision
        catalog = snapshot.packs.isEmpty ? [.lumaSummary] : snapshot.packs
        applyHostProfile(snapshot.profile)
        loadActivePackIfNeeded()
        preloadSpritePreviews()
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
        Task { [weak self] in
            await self?.ensureSpriteLoaded(for: summary)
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
