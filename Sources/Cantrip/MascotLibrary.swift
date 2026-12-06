import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers

/// Unified host-side mascot profile and multi-pack library shared across all Cantrip clients
/// (Mac host, Gateway Mac, iOS, Familiar, Web, Windows) and Apple Watch without reinstalling apps.
///
/// Storage (private to this Mac, never committed to git):
///   ~/Library/Application Support/Cantrip/Mascots/
///     profile.json          — canonical { name, activeMascotID, updatedAt }
///     <pack-id>/
///       manifest.json       — version 2 pack manifest (kind: "vector" or "sprite")
///       idle.png, blink.png, listening.png, thinking.png, speaking.png, sleeping.png (sprite packs)
///
/// Existing ~/Library/Application Support/Cantrip/PrivateMascot/ (version 1) remains fully
/// supported and exposed both via legacy GET /api/v1/mascot and as pack id "personal".
final class MascotLibrary: @unchecked Sendable {
    static let shared = MascotLibrary()

    static let defaultName = "Pip"
    static let maximumNameLength = 20
    static let defaultActiveMascotID = "luma"
    static let builtInIDs: [String] = ["luma", "starryPlush", "dinoHoodie", "pandaKitty"]
    static let reservedIDs: Set<String> = ["luma", "starryPlush", "dinoHoodie", "pandaKitty", "personal", "profile", "generate", "import"]
    static let validFrameStates: [String] = ["idle", "blink", "listening", "thinking", "speaking", "sleeping"]
    static let maxFrameBytes = 2_000_000
    static let maxFrameDimension = 1024

    static var defaultRootDirectory: URL {
        (CantripPaths.xctestHomeDirectory ?? FileManager.default.homeDirectoryForCurrentUser)
            .appendingPathComponent("Library/Application Support/Cantrip/Mascots", isDirectory: true)
    }

    // MARK: - Models

    struct Palette: Codable, Equatable, Sendable {
        let bgTop: String
        let bgBottom: String
        let primary: String
        let secondary: String
        let accent: String
        let eye: String
        let cheek: String
        let ink: String

        static let luma = Palette(
            bgTop: "#192842",
            bgBottom: "#000000",
            primary: "#F5F1FF",
            secondary: "#7C63E6",
            accent: "#5CE8DC",
            eye: "#5CE8DC",
            cheek: "#FF7EB3",
            ink: "#181233"
        )
    }

    struct VectorSpec: Codable, Equatable, Sendable {
        /// spiritFox | plushHood | owl | visorBot | slime | catSpirit | orb
        let archetype: String
        /// tallFox | roundPlush | cat | tuftedOwl | antenna | none
        let earStyle: String
        /// luminous | round | visor | almond | sparkle
        let eyeStyle: String
        /// waveFox | catHook | wings | halo | none
        let tailStyle: String
        /// diamondRune | starPin | crescent | bolt | heart | none
        let markStyle: String
        /// none | glasses | scarf | crown | halo | leaf
        let accessory: String

        static let luma = VectorSpec(
            archetype: "spiritFox",
            earStyle: "tallFox",
            eyeStyle: "luminous",
            tailStyle: "waveFox",
            markStyle: "diamondRune",
            accessory: "none"
        )

        static let validArchetypes: Set<String> = ["spiritFox", "plushHood", "owl", "visorBot", "slime", "catSpirit", "orb"]
        static let validEarStyles: Set<String> = ["tallFox", "roundPlush", "cat", "tuftedOwl", "antenna", "none"]
        static let validEyeStyles: Set<String> = ["luminous", "round", "visor", "almond", "sparkle"]
        static let validTailStyles: Set<String> = ["waveFox", "catHook", "wings", "halo", "none"]
        static let validMarkStyles: Set<String> = ["diamondRune", "starPin", "crescent", "bolt", "heart", "none"]
        static let validAccessories: Set<String> = ["none", "glasses", "scarf", "crown", "halo", "leaf"]

        var isValid: Bool {
            Self.validArchetypes.contains(archetype)
                && Self.validEarStyles.contains(earStyle)
                && Self.validEyeStyles.contains(eyeStyle)
                && Self.validTailStyles.contains(tailStyle)
                && Self.validMarkStyles.contains(markStyle)
                && Self.validAccessories.contains(accessory)
        }
    }

    struct PackManifest: Codable, Equatable, Sendable {
        let version: Int
        let id: String
        let title: String
        let summary: String
        /// "vector" | "sprite" | "builtin"
        let kind: String
        /// "fullscreen" | "square"
        let aspectMode: String
        let sparkX: Double
        let sparkY: Double
        let palette: Palette?
        let vectorSpec: VectorSpec?
        /// state -> filename (e.g. "idle" -> "idle.png")
        let frames: [String: String]?
        let prompt: String?
        let createdAt: TimeInterval?
    }

    struct Profile: Codable, Equatable, Sendable {
        let name: String
        let activeMascotID: String
        let updatedAt: TimeInterval
        let revision: String

        var json: [String: Any] {
            [
                "name": name,
                "activeMascotID": activeMascotID,
                "updatedAt": updatedAt,
                "revision": revision,
            ]
        }
    }

    private struct StoredProfile: Codable {
        var name: String
        var activeMascotID: String
        var updatedAt: TimeInterval
    }

    struct PackSummary: Codable, Equatable, Sendable {
        let id: String
        let title: String
        let summary: String
        let kind: String
        let builtIn: Bool
        let revision: String
        let aspectMode: String
        let sparkX: Double
        let sparkY: Double
        let palette: Palette?
        let vectorSpec: VectorSpec?
        let availableStates: [String]
        let prompt: String?
    }

    struct PackPayload: Codable, Equatable, Sendable {
        let version: Int
        let id: String
        let title: String
        let summary: String
        let kind: String
        let builtIn: Bool
        let revision: String
        let aspectMode: String
        let sparkX: Double
        let sparkY: Double
        let palette: Palette?
        let vectorSpec: VectorSpec?
        /// state -> PNG data (encoded as base64 in JSON)
        let frames: [String: Data]
        let prompt: String?
    }

    struct CatalogSnapshot: Codable, Equatable, Sendable {
        let profile: Profile
        let catalogRevision: String
        let packs: [PackSummary]
    }

    enum Failure: LocalizedError, Equatable {
        case invalidID
        case invalidManifest(String)
        case invalidFrame(String)
        case notFound(String)
        case protectedPack(String)

        var errorDescription: String? {
            switch self {
            case .invalidID:
                return "Mascot pack IDs must be 1–48 lowercase letters, digits, hyphens, or underscores."
            case .invalidManifest(let detail):
                return "Invalid mascot manifest: \(detail)"
            case .invalidFrame(let detail):
                return "Invalid mascot image frame: \(detail)"
            case .notFound(let id):
                return "Mascot pack '\(id)' was not found on this Mac."
            case .protectedPack(let id):
                return "Built-in mascot '\(id)' cannot be modified or deleted."
            }
        }
    }

    // MARK: - Storage

    private let rootDirectory: URL
    private let privateMascotStore: PrivateMascot.Store
    private let lock = NSLock()

    init(
        rootDirectory: URL = MascotLibrary.defaultRootDirectory,
        privateMascotStore: PrivateMascot.Store = PrivateMascot.Store()
    ) {
        self.rootDirectory = rootDirectory
        self.privateMascotStore = privateMascotStore
    }

    // MARK: - Normalization & Validation

    static func sanitizeName(_ raw: String) -> String {
        let trimmed = raw
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines)
            .joined(separator: " ")
        return trimmed.isEmpty ? defaultName : String(trimmed.prefix(maximumNameLength))
    }

    static func isValidCustomID(_ id: String) -> Bool {
        guard (1...48).contains(id.count), !reservedIDs.contains(id) else { return false }
        guard let first = id.unicodeScalars.first,
              (97...122).contains(first.value) || (48...57).contains(first.value) else { return false }
        return id.unicodeScalars.allSatisfy {
            (97...122).contains($0.value) || (48...57).contains($0.value) || $0.value == 45 || $0.value == 95
        }
    }

    static func isValidHexColor(_ value: String) -> Bool {
        guard value.hasPrefix("#") else { return false }
        let hex = value.dropFirst()
        guard hex.count == 6 || hex.count == 8 else { return false }
        return hex.unicodeScalars.allSatisfy {
            (48...57).contains($0.value) || (65...70).contains($0.value) || (97...102).contains($0.value)
        }
    }

    static func isValidPalette(_ palette: Palette) -> Bool {
        [palette.bgTop, palette.bgBottom, palette.primary, palette.secondary,
         palette.accent, palette.eye, palette.cheek, palette.ink].allSatisfy(isValidHexColor)
    }

    static func slugify(_ raw: String, fallback: String = "custom-mascot") -> String {
        let lower = raw.lowercased()
        var out = ""
        var prevDash = false
        for scalar in lower.unicodeScalars {
            if (97...122).contains(scalar.value) || (48...57).contains(scalar.value) {
                out.unicodeScalars.append(scalar)
                prevDash = false
            } else if !prevDash && !out.isEmpty {
                out.append("-")
                prevDash = true
            }
            if out.count >= 36 { break }
        }
        while out.hasSuffix("-") { out.removeLast() }
        if out.isEmpty || reservedIDs.contains(out) {
            return fallback
        }
        return out
    }

    private static func sha256Hex(_ chunks: [Data]) -> String {
        var hasher = SHA256()
        for chunk in chunks { hasher.update(data: chunk) }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    private static func profileRevision(name: String, activeMascotID: String) -> String {
        sha256Hex([Data("mascot-profile-v1|\(name)|\(activeMascotID)".utf8)])
    }

    // MARK: - Profile Read / Write

    func profile() -> Profile {
        lock.lock()
        defer { lock.unlock() }
        return readProfileLocked()
    }

    @discardableResult
    func updateProfile(name: String? = nil, activeMascotID: String? = nil) throws -> Profile {
        lock.lock()
        defer { lock.unlock() }

        var stored = readStoredProfileLocked()
        if let name {
            stored.name = Self.sanitizeName(name)
        }
        if let activeMascotID {
            let trimmed = activeMascotID.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmed.isEmpty else { throw Failure.invalidID }
            guard packExistsLocked(id: trimmed) else {
                throw Failure.notFound(trimmed)
            }
            stored.activeMascotID = trimmed
        }
        stored.updatedAt = Date().timeIntervalSince1970
        try writeStoredProfileLocked(stored)
        return Profile(
            name: stored.name,
            activeMascotID: stored.activeMascotID,
            updatedAt: stored.updatedAt,
            revision: Self.profileRevision(name: stored.name, activeMascotID: stored.activeMascotID)
        )
    }

    // MARK: - Catalog & Pack Loading

    func catalog() -> CatalogSnapshot {
        lock.lock()
        defer { lock.unlock() }

        let currentProfile = readProfileLocked()
        var summaries = Self.builtInSummaries()
        if let personal = try? privateMascotStore.snapshot() {
            summaries.append(PackSummary(
                id: "personal",
                title: "Personal Mascot",
                summary: "Private artwork stored on this Mac",
                kind: "sprite",
                builtIn: false,
                revision: personal.revision,
                aspectMode: "square",
                sparkX: personal.sparkX,
                sparkY: personal.sparkY,
                palette: nil,
                vectorSpec: nil,
                availableStates: ["idle", "blink"],
                prompt: nil
            ))
        }
        for custom in loadCustomPackSummariesLocked() {
            summaries.append(custom)
        }

        let catalogChunks: [Data] = [Data(currentProfile.revision.utf8)]
            + summaries.map { Data("\($0.id):\($0.revision)|".utf8) }
        let catalogRev = Self.sha256Hex(catalogChunks)
        return CatalogSnapshot(profile: currentProfile, catalogRevision: catalogRev, packs: summaries)
    }

    func packPayload(id: String, maxDimension: Int? = nil) throws -> PackPayload {
        lock.lock()
        defer { lock.unlock() }

        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if let builtIn = Self.builtInSummaries().first(where: { $0.id == cleanID }) {
            return PackPayload(
                version: 2,
                id: builtIn.id,
                title: builtIn.title,
                summary: builtIn.summary,
                kind: builtIn.kind,
                builtIn: true,
                revision: builtIn.revision,
                aspectMode: builtIn.aspectMode,
                sparkX: builtIn.sparkX,
                sparkY: builtIn.sparkY,
                palette: builtIn.palette,
                vectorSpec: builtIn.vectorSpec,
                frames: [:],
                prompt: nil
            )
        }
        if cleanID == "personal" {
            guard let snap = try privateMascotStore.snapshot() else {
                throw Failure.notFound(cleanID)
            }
            var frames: [String: Data] = [
                "idle": try Self.maybeDownscalePNG(snap.portrait, maxDimension: maxDimension),
                "blink": try Self.maybeDownscalePNG(snap.blink, maxDimension: maxDimension),
            ]
            if frames["idle"] == nil { frames["idle"] = snap.portrait }
            return PackPayload(
                version: 2,
                id: "personal",
                title: "Personal Mascot",
                summary: "Private artwork stored on this Mac",
                kind: "sprite",
                builtIn: false,
                revision: snap.revision,
                aspectMode: "square",
                sparkX: snap.sparkX,
                sparkY: snap.sparkY,
                palette: nil,
                vectorSpec: nil,
                frames: frames,
                prompt: nil
            )
        }
        guard Self.isValidCustomID(cleanID) else { throw Failure.invalidID }
        return try loadCustomPackPayloadLocked(id: cleanID, maxDimension: maxDimension)
    }

    // MARK: - Pack Installation, Generation & Deletion

    @discardableResult
    func installPack(
        manifest: PackManifest,
        frames: [String: Data] = [:],
        sourceSVG: String? = nil,
        activate: Bool = false
    ) throws -> PackSummary {
        lock.lock()
        defer { lock.unlock() }

        guard Self.isValidCustomID(manifest.id) else {
            if Self.reservedIDs.contains(manifest.id) { throw Failure.protectedPack(manifest.id) }
            throw Failure.invalidID
        }
        try Self.validateManifest(manifest, providedFrames: frames)

        try ensureRootDirectoryLocked()
        let packDir = rootDirectory.appendingPathComponent(manifest.id, isDirectory: true)
        let stagingDir = rootDirectory.appendingPathComponent(".staging-\(manifest.id)-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: stagingDir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: stagingDir) }

        var normalizedFrameMap: [String: String]?
        if manifest.kind == "sprite" {
            var map: [String: String] = [:]
            for state in Self.validFrameStates {
                guard let data = frames[state] else { continue }
                try Self.validatePNGData(data, state: state)
                let filename = "\(state).png"
                let fileURL = stagingDir.appendingPathComponent(filename)
                try data.write(to: fileURL, options: .atomic)
                try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
                map[state] = filename
            }
            guard map["idle"] != nil else {
                throw Failure.invalidFrame("Sprite mascot packs require at least an 'idle' PNG frame.")
            }
            normalizedFrameMap = map
        }

        let normalized = PackManifest(
            version: 2,
            id: manifest.id,
            title: String(manifest.title.trimmingCharacters(in: .whitespacesAndNewlines).prefix(40)),
            summary: String(manifest.summary.trimmingCharacters(in: .whitespacesAndNewlines).prefix(140)),
            kind: manifest.kind,
            aspectMode: manifest.aspectMode == "square" ? "square" : "fullscreen",
            sparkX: min(max(manifest.sparkX, 0), 1),
            sparkY: min(max(manifest.sparkY, 0), 1),
            palette: manifest.palette,
            vectorSpec: manifest.vectorSpec,
            frames: normalizedFrameMap,
            prompt: manifest.prompt.map { String($0.trimmingCharacters(in: .whitespacesAndNewlines).prefix(280)) },
            createdAt: manifest.createdAt ?? Date().timeIntervalSince1970
        )

        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let manifestData = try encoder.encode(normalized)
        let manifestURL = stagingDir.appendingPathComponent("manifest.json")
        try manifestData.write(to: manifestURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: manifestURL.path)

        if let sourceSVG, !sourceSVG.isEmpty {
            let svgURL = stagingDir.appendingPathComponent("source.svg")
            try Data(sourceSVG.utf8).write(to: svgURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: svgURL.path)
        }

        if FileManager.default.fileExists(atPath: packDir.path) {
            try FileManager.default.removeItem(at: packDir)
        }
        try FileManager.default.moveItem(at: stagingDir, to: packDir)
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: packDir.path)

        let summary = try loadCustomPackSummaryLocked(id: normalized.id)
        if activate {
            var stored = readStoredProfileLocked()
            stored.activeMascotID = normalized.id
            stored.updatedAt = Date().timeIntervalSince1970
            try writeStoredProfileLocked(stored)
        }
        return summary
    }

    /// Installs a mascot pack from an existing folder on disk containing manifest.json (+ PNGs for sprite packs).
    @discardableResult
    func installFromDirectory(_ sourceDir: URL, idOverride: String? = nil, activate: Bool = false) throws -> PackSummary {
        let manifestURL = sourceDir.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw Failure.invalidManifest("Missing manifest.json in \(sourceDir.path)")
        }
        let raw = try Data(contentsOf: manifestURL)
        let decoded = try JSONDecoder().decode(PackManifest.self, from: raw)
        let resolvedID = idOverride.map { Self.slugify($0) } ?? decoded.id
        var frames: [String: Data] = [:]
        if decoded.kind == "sprite", let frameMap = decoded.frames {
            for (state, fileName) in frameMap where Self.validFrameStates.contains(state) {
                guard !fileName.contains("/"), !fileName.contains("..") else {
                    throw Failure.invalidFrame("Unsafe frame path '\(fileName)'.")
                }
                let url = sourceDir.appendingPathComponent(fileName)
                guard FileManager.default.fileExists(atPath: url.path) else {
                    throw Failure.invalidFrame("Missing frame file '\(fileName)'.")
                }
                frames[state] = try Data(contentsOf: url)
            }
        }
        let adjusted = PackManifest(
            version: decoded.version,
            id: resolvedID,
            title: decoded.title,
            summary: decoded.summary,
            kind: decoded.kind,
            aspectMode: decoded.aspectMode,
            sparkX: decoded.sparkX,
            sparkY: decoded.sparkY,
            palette: decoded.palette,
            vectorSpec: decoded.vectorSpec,
            frames: decoded.frames,
            prompt: decoded.prompt,
            createdAt: decoded.createdAt
        )
        return try installPack(manifest: adjusted, frames: frames, activate: activate)
    }

    /// Generates and installs a brand-new dynamic vector mascot pack directly on the Mac host
    /// from a natural-language prompt so all clients and Apple Watch can hot-load it immediately
    /// without reinstalling any app.
    @discardableResult
    func generatePack(
        prompt: String,
        title: String? = nil,
        id: String? = nil,
        activate: Bool = true
    ) throws -> PackSummary {
        let cleanedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedPrompt.isEmpty else {
            throw Failure.invalidManifest("Describe the mascot you want to generate.")
        }
        let synthesized = Self.synthesizeVectorManifest(
            prompt: cleanedPrompt,
            titleOverride: title,
            idOverride: id,
            existingIDs: Set(catalog().packs.map(\.id))
        )
        return try installPack(manifest: synthesized, frames: [:], activate: activate)
    }

    func deletePack(id: String) throws {
        lock.lock()
        defer { lock.unlock() }

        let cleanID = id.trimmingCharacters(in: .whitespacesAndNewlines)
        if Self.reservedIDs.contains(cleanID) { throw Failure.protectedPack(cleanID) }
        guard Self.isValidCustomID(cleanID) else { throw Failure.invalidID }
        let packDir = rootDirectory.appendingPathComponent(cleanID, isDirectory: true)
        guard FileManager.default.fileExists(atPath: packDir.path) else {
            throw Failure.notFound(cleanID)
        }
        try FileManager.default.removeItem(at: packDir)

        var stored = readStoredProfileLocked()
        if stored.activeMascotID == cleanID {
            stored.activeMascotID = Self.defaultActiveMascotID
            stored.updatedAt = Date().timeIntervalSince1970
            try writeStoredProfileLocked(stored)
        }
    }

    // MARK: - Prompt-to-Mascot Synthesizer

    static func synthesizeVectorManifest(
        prompt: String,
        titleOverride: String? = nil,
        idOverride: String? = nil,
        existingIDs: Set<String> = []
    ) -> PackManifest {
        let lower = prompt.lowercased()
        let seedHash = SHA256.hash(data: Data(lower.utf8))
        let bytes = Array(seedHash)
        func pick<T>(_ items: [T], slot: Int) -> T {
            items[Int(bytes[slot % bytes.count]) % items.count]
        }

        // 1. Archetype & silhouette from prompt keywords (or deterministic hash fallback)
        let archetype: String
        let defaultEars: String
        let defaultTail: String
        let defaultEyes: String
        if lower.contains("fox") || lower.contains("kitsune") || lower.contains("wolf") || lower.contains("luma") {
            archetype = "spiritFox"; defaultEars = "tallFox"; defaultTail = "waveFox"; defaultEyes = "luminous"
        } else if lower.contains("owl") || lower.contains("bird") || lower.contains("phoenix") || lower.contains("raven") {
            archetype = "owl"; defaultEars = "tuftedOwl"; defaultTail = "wings"; defaultEyes = "round"
        } else if lower.contains("bot") || lower.contains("robot") || lower.contains("visor") || lower.contains("cyber") || lower.contains("mech") || lower.contains("mochi") {
            archetype = "visorBot"; defaultEars = "antenna"; defaultTail = "halo"; defaultEyes = "visor"
        } else if lower.contains("cat") || lower.contains("kitty") || lower.contains("neko") || lower.contains("lynx") {
            archetype = "catSpirit"; defaultEars = "cat"; defaultTail = "catHook"; defaultEyes = "almond"
        } else if lower.contains("slime") || lower.contains("blob") || lower.contains("ghost") || lower.contains("jelly") || lower.contains("cloud") {
            archetype = "slime"; defaultEars = "none"; defaultTail = "halo"; defaultEyes = "sparkle"
        } else if lower.contains("orb") || lower.contains("wisp") || lower.contains("star") || lower.contains("spirit") || lower.contains("planet") {
            archetype = "orb"; defaultEars = "none"; defaultTail = "halo"; defaultEyes = "luminous"
        } else if lower.contains("plush") || lower.contains("bear") || lower.contains("hoodie") || lower.contains("bunny") || lower.contains("panda") {
            archetype = "plushHood"; defaultEars = "roundPlush"; defaultTail = "none"; defaultEyes = "round"
        } else {
            let chosen = pick(["spiritFox", "owl", "catSpirit", "visorBot", "plushHood", "orb"], slot: 0)
            archetype = chosen
            switch chosen {
            case "spiritFox": defaultEars = "tallFox"; defaultTail = "waveFox"; defaultEyes = "luminous"
            case "owl": defaultEars = "tuftedOwl"; defaultTail = "wings"; defaultEyes = "round"
            case "catSpirit": defaultEars = "cat"; defaultTail = "catHook"; defaultEyes = "almond"
            case "visorBot": defaultEars = "antenna"; defaultTail = "halo"; defaultEyes = "visor"
            case "plushHood": defaultEars = "roundPlush"; defaultTail = "none"; defaultEyes = "round"
            default: defaultEars = "none"; defaultTail = "halo"; defaultEyes = "luminous"
            }
        }

        // 2. Forehead mark & accessory
        let markStyle: String
        if lower.contains("moon") || lower.contains("crescent") || lower.contains("lunar") { markStyle = "crescent" }
        else if lower.contains("bolt") || lower.contains("electric") || lower.contains("spark") || lower.contains("thunder") { markStyle = "bolt" }
        else if lower.contains("heart") || lower.contains("love") || lower.contains("cute") { markStyle = "heart" }
        else if lower.contains("star") || lower.contains("cosmic") || lower.contains("nebula") { markStyle = "starPin" }
        else if lower.contains("rune") || lower.contains("diamond") || lower.contains("crystal") { markStyle = "diamondRune" }
        else { markStyle = pick(["diamondRune", "starPin", "crescent", "bolt", "heart"], slot: 1) }

        let accessory: String
        if lower.contains("crown") || lower.contains("royal") || lower.contains("king") || lower.contains("queen") { accessory = "crown" }
        else if lower.contains("scarf") || lower.contains("cozy") || lower.contains("winter") { accessory = "scarf" }
        else if lower.contains("glass") || lower.contains("goggle") || lower.contains("nerd") { accessory = "glasses" }
        else if lower.contains("halo") || lower.contains("angel") || lower.contains("celestial") { accessory = "halo" }
        else if lower.contains("leaf") || lower.contains("forest") || lower.contains("moss") || lower.contains("bamboo") { accessory = "leaf" }
        else { accessory = "none" }

        // 3. Curated OLED-friendly high-contrast color themes
        let palette: Palette
        if lower.contains("ember") || lower.contains("fire") || lower.contains("flame") || lower.contains("crimson") || lower.contains("sunset") || lower.contains("red") || lower.contains("orange") {
            palette = Palette(bgTop: "#33141E", bgBottom: "#000000", primary: "#FFF1E6", secondary: "#E85D3F", accent: "#FFB703", eye: "#FFD166", cheek: "#FF6B6B", ink: "#240B14")
        } else if lower.contains("emerald") || lower.contains("jade") || lower.contains("forest") || lower.contains("mint") || lower.contains("green") || lower.contains("moss") {
            palette = Palette(bgTop: "#0F2B24", bgBottom: "#000000", primary: "#EBFFF7", secondary: "#2DA87E", accent: "#6FFFE9", eye: "#7BF1A8", cheek: "#FF9EBB", ink: "#0B201A")
        } else if lower.contains("sakura") || lower.contains("pink") || lower.contains("peach") || lower.contains("cherry") || lower.contains("rose") || lower.contains("pastel") {
            palette = Palette(bgTop: "#2E1730", bgBottom: "#000000", primary: "#FFF0F7", secondary: "#D972B2", accent: "#FFD6E8", eye: "#7CE8FF", cheek: "#FF6EA9", ink: "#281129")
        } else if lower.contains("gold") || lower.contains("solar") || lower.contains("sun") || lower.contains("amber") || lower.contains("honey") {
            palette = Palette(bgTop: "#2B2111", bgBottom: "#000000", primary: "#FFF9E6", secondary: "#D9932B", accent: "#FFE169", eye: "#5CE8DC", cheek: "#FF8C69", ink: "#221608")
        } else if lower.contains("ocean") || lower.contains("ice") || lower.contains("frost") || lower.contains("arctic") || lower.contains("cyan") || lower.contains("blue") || lower.contains("sapphire") {
            palette = Palette(bgTop: "#0E223D", bgBottom: "#000000", primary: "#EFF8FF", secondary: "#3E82E6", accent: "#6FF2FF", eye: "#7AF7FF", cheek: "#FF8FC2", ink: "#0A172E")
        } else if lower.contains("midnight") || lower.contains("obsidian") || lower.contains("shadow") || lower.contains("noir") || lower.contains("void") {
            palette = Palette(bgTop: "#1A1B2E", bgBottom: "#000000", primary: "#D8DDF2", secondary: "#4C528A", accent: "#A88BFF", eye: "#72F5E5", cheek: "#FF78AC", ink: "#0E0F1C")
        } else {
            let themes: [Palette] = [
                .luma,
                Palette(bgTop: "#26163B", bgBottom: "#000000", primary: "#F8F0FF", secondary: "#A35DE6", accent: "#7CF5E8", eye: "#FFE169", cheek: "#FF7EB3", ink: "#1B0E2B"),
                Palette(bgTop: "#0E2936", bgBottom: "#000000", primary: "#ECFDFF", secondary: "#3A9BC4", accent: "#80FFDB", eye: "#FFD166", cheek: "#FF8FAB", ink: "#081C26"),
                Palette(bgTop: "#2B182E", bgBottom: "#000000", primary: "#FFF2FA", secondary: "#C462A8", accent: "#80EDFF", eye: "#80EDFF", cheek: "#FF75A0", ink: "#220F24"),
            ]
            palette = pick(themes, slot: 2)
        }

        // 4. Clean title & unique ID
        let derivedTitle: String = {
            if let titleOverride, !titleOverride.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return String(titleOverride.trimmingCharacters(in: .whitespacesAndNewlines).prefix(32))
            }
            let stopWords: Set<String> = [
                "a", "an", "the", "with", "and", "in", "of", "for", "that", "make", "create", "generate", "new", "mascot", "cute",
            ]
            let words = prompt
                .components(separatedBy: CharacterSet.alphanumerics.inverted)
                .filter { !$0.isEmpty && !stopWords.contains($0.lowercased()) }
                .prefix(3)
                .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
            return words.isEmpty ? "Custom Familiar" : words.joined(separator: " ")
        }()

        let baseSlug = Self.slugify(idOverride ?? derivedTitle, fallback: "familiar-\(bytes[0])")
        var uniqueID = baseSlug
        var suffix = 2
        while existingIDs.contains(uniqueID) || Self.reservedIDs.contains(uniqueID) {
            uniqueID = "\(String(baseSlug.prefix(40)))-\(suffix)"
            suffix += 1
        }

        let summary = String(prompt.trimmingCharacters(in: .whitespacesAndNewlines).prefix(120))
        return PackManifest(
            version: 2,
            id: uniqueID,
            title: derivedTitle,
            summary: summary,
            kind: "vector",
            aspectMode: "fullscreen",
            sparkX: 0.5,
            sparkY: 0.28,
            palette: palette,
            vectorSpec: VectorSpec(
                archetype: archetype,
                earStyle: defaultEars,
                eyeStyle: defaultEyes,
                tailStyle: defaultTail,
                markStyle: markStyle,
                accessory: accessory
            ),
            frames: nil,
            prompt: prompt,
            createdAt: Date().timeIntervalSince1970
        )
    }

    // MARK: - Built-In Definitions

    static func builtInSummaries() -> [PackSummary] {
        let lumaRev = sha256Hex([Data("builtin:luma:v2".utf8)])
        let starryRev = sha256Hex([Data("builtin:starryPlush:v1".utf8)])
        let dinoRev = sha256Hex([Data("builtin:dinoHoodie:v1".utf8)])
        let pandaRev = sha256Hex([Data("builtin:pandaKitty:v1".utf8)])
        return [
            PackSummary(
                id: "luma",
                title: "Luma",
                summary: "Luminous spirit-fox familiar with glowing cyan ears and sound-wave tail",
                kind: "vector",
                builtIn: true,
                revision: lumaRev,
                aspectMode: "fullscreen",
                sparkX: 0.5,
                sparkY: 0.34,
                palette: .luma,
                vectorSpec: .luma,
                availableStates: validFrameStates,
                prompt: nil
            ),
            PackSummary(
                id: "starryPlush",
                title: "Starry Plush",
                summary: "Fluffy purple hood with a gold star pin",
                kind: "builtin",
                builtIn: true,
                revision: starryRev,
                aspectMode: "square",
                sparkX: 0.5,
                sparkY: 0.25,
                palette: nil,
                vectorSpec: nil,
                availableStates: validFrameStates,
                prompt: nil
            ),
            PackSummary(
                id: "dinoHoodie",
                title: "Dino Hoodie",
                summary: "Green fleece hood with spikes and soft teeth",
                kind: "builtin",
                builtIn: true,
                revision: dinoRev,
                aspectMode: "square",
                sparkX: 0.5,
                sparkY: 0.25,
                palette: nil,
                vectorSpec: nil,
                availableStates: validFrameStates,
                prompt: nil
            ),
            PackSummary(
                id: "pandaKitty",
                title: "Panda Kitty",
                summary: "British Shorthair cat in a panda onesie",
                kind: "builtin",
                builtIn: true,
                revision: pandaRev,
                aspectMode: "square",
                sparkX: 0.5,
                sparkY: 0.25,
                palette: nil,
                vectorSpec: nil,
                availableStates: validFrameStates,
                prompt: nil
            ),
        ]
    }

    // MARK: - Private Helpers (lock held)

    private var profileURL: URL {
        rootDirectory.appendingPathComponent("profile.json")
    }

    private func ensureRootDirectoryLocked() throws {
        if !FileManager.default.fileExists(atPath: rootDirectory.path) {
            try FileManager.default.createDirectory(
                at: rootDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
        }
    }

    private func readStoredProfileLocked() -> StoredProfile {
        guard let data = try? Data(contentsOf: profileURL),
              let decoded = try? JSONDecoder().decode(StoredProfile.self, from: data) else {
            return StoredProfile(name: Self.defaultName, activeMascotID: Self.defaultActiveMascotID, updatedAt: 0)
        }
        let name = Self.sanitizeName(decoded.name)
        let active = packExistsLocked(id: decoded.activeMascotID) ? decoded.activeMascotID : Self.defaultActiveMascotID
        return StoredProfile(name: name, activeMascotID: active, updatedAt: decoded.updatedAt)
    }

    private func readProfileLocked() -> Profile {
        let stored = readStoredProfileLocked()
        return Profile(
            name: stored.name,
            activeMascotID: stored.activeMascotID,
            updatedAt: stored.updatedAt,
            revision: Self.profileRevision(name: stored.name, activeMascotID: stored.activeMascotID)
        )
    }

    private func writeStoredProfileLocked(_ stored: StoredProfile) throws {
        try ensureRootDirectoryLocked()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(stored)
        try data.write(to: profileURL, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: profileURL.path)
    }

    private func packExistsLocked(id: String) -> Bool {
        if Self.builtInIDs.contains(id) { return true }
        if id == "personal" { return (try? privateMascotStore.snapshot()) != nil }
        guard Self.isValidCustomID(id) else { return false }
        let manifestURL = rootDirectory
            .appendingPathComponent(id, isDirectory: true)
            .appendingPathComponent("manifest.json")
        return FileManager.default.fileExists(atPath: manifestURL.path)
    }

    private func loadCustomPackSummariesLocked() -> [PackSummary] {
        guard let entries = try? FileManager.default.contentsOfDirectory(
            at: rootDirectory,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var summaries: [PackSummary] = []
        for entry in entries.sorted(by: { $0.lastPathComponent < $1.lastPathComponent }) {
            let id = entry.lastPathComponent
            guard Self.isValidCustomID(id) else { continue }
            guard let values = try? entry.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]),
                  values.isDirectory == true, values.isSymbolicLink != true else { continue }
            if let summary = try? loadCustomPackSummaryLocked(id: id) {
                summaries.append(summary)
            }
        }
        return summaries
    }

    private func loadCustomPackSummaryLocked(id: String) throws -> PackSummary {
        let payload = try loadCustomPackPayloadLocked(id: id, maxDimension: nil)
        let states = payload.kind == "sprite"
            ? Self.validFrameStates.filter { payload.frames[$0] != nil }
            : Self.validFrameStates
        return PackSummary(
            id: payload.id,
            title: payload.title,
            summary: payload.summary,
            kind: payload.kind,
            builtIn: false,
            revision: payload.revision,
            aspectMode: payload.aspectMode,
            sparkX: payload.sparkX,
            sparkY: payload.sparkY,
            palette: payload.palette,
            vectorSpec: payload.vectorSpec,
            availableStates: states,
            prompt: payload.prompt
        )
    }

    private func loadCustomPackPayloadLocked(id: String, maxDimension: Int?) throws -> PackPayload {
        let packDir = rootDirectory.appendingPathComponent(id, isDirectory: true)
        let manifestURL = packDir.appendingPathComponent("manifest.json")
        guard FileManager.default.fileExists(atPath: manifestURL.path) else {
            throw Failure.notFound(id)
        }
        let manifestData = try Data(contentsOf: manifestURL)
        guard manifestData.count <= 65_536 else {
            throw Failure.invalidManifest("manifest.json exceeds 64 KB.")
        }
        let manifest = try JSONDecoder().decode(PackManifest.self, from: manifestData)
        guard manifest.id == id else {
            throw Failure.invalidManifest("Manifest id '\(manifest.id)' does not match directory '\(id)'.")
        }

        var hashChunks: [Data] = [manifestData]
        var frames: [String: Data] = [:]
        if manifest.kind == "sprite", let map = manifest.frames {
            for state in Self.validFrameStates {
                guard let fileName = map[state] else { continue }
                guard !fileName.contains("/"), !fileName.contains("..") else {
                    throw Failure.invalidFrame("Unsafe frame filename '\(fileName)'.")
                }
                let url = packDir.appendingPathComponent(fileName)
                let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
                guard values.isRegularFile == true, values.isSymbolicLink != true else {
                    throw Failure.invalidFrame("Frame '\(fileName)' must be a regular file.")
                }
                let raw = try Data(contentsOf: url)
                try Self.validatePNGData(raw, state: state)
                hashChunks.append(Data(state.utf8))
                hashChunks.append(raw)
                frames[state] = try Self.maybeDownscalePNG(raw, maxDimension: maxDimension)
            }
        }
        try Self.validateManifest(manifest, providedFrames: frames)
        let revision = Self.sha256Hex(hashChunks)
        return PackPayload(
            version: 2,
            id: manifest.id,
            title: manifest.title,
            summary: manifest.summary,
            kind: manifest.kind,
            builtIn: false,
            revision: revision,
            aspectMode: manifest.aspectMode,
            sparkX: manifest.sparkX,
            sparkY: manifest.sparkY,
            palette: manifest.palette,
            vectorSpec: manifest.vectorSpec,
            frames: frames,
            prompt: manifest.prompt
        )
    }

    private static func validateManifest(_ manifest: PackManifest, providedFrames: [String: Data]) throws {
        guard manifest.version == 2 else {
            throw Failure.invalidManifest("Unsupported manifest version \(manifest.version); expected 2.")
        }
        let title = manifest.title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !title.isEmpty else { throw Failure.invalidManifest("Title is required.") }
        guard manifest.sparkX.isFinite, manifest.sparkY.isFinite,
              (0...1).contains(manifest.sparkX), (0...1).contains(manifest.sparkY) else {
            throw Failure.invalidManifest("sparkX and sparkY must be in 0...1.")
        }
        switch manifest.kind {
        case "vector":
            guard let palette = manifest.palette, isValidPalette(palette) else {
                throw Failure.invalidManifest("Vector packs require valid hex palette colors.")
            }
            guard let spec = manifest.vectorSpec, spec.isValid else {
                throw Failure.invalidManifest("Vector packs require a valid vectorSpec.")
            }
        case "sprite":
            guard providedFrames["idle"] != nil else {
                throw Failure.invalidFrame("Sprite packs require an 'idle' PNG frame.")
            }
        default:
            throw Failure.invalidManifest("Unsupported pack kind '\(manifest.kind)'. Use 'vector' or 'sprite'.")
        }
    }

    private static func validatePNGData(_ data: Data, state: String) throws {
        guard (1...maxFrameBytes).contains(data.count),
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetType(source) as String? == UTType.png.identifier,
              CGImageSourceGetCount(source) == 1,
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              (1...maxFrameDimension).contains(width),
              (1...maxFrameDimension).contains(height),
              max(Double(width) / Double(height), Double(height) / Double(width)) <= 2.0,
              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil
        else {
            throw Failure.invalidFrame("'\(state)' must be a valid single-frame PNG up to \(maxFrameDimension)px and 2 MB.")
        }
    }

    private static func maybeDownscalePNG(_ data: Data, maxDimension: Int?) throws -> Data {
        guard let maxDimension, maxDimension >= 64, maxDimension < maxFrameDimension,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = props[kCGImagePropertyPixelWidth] as? Int,
              let height = props[kCGImagePropertyPixelHeight] as? Int,
              max(width, height) > maxDimension else {
            return data
        }
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceThumbnailMaxPixelSize: maxDimension,
            kCGImageSourceCreateThumbnailWithTransform: true,
        ]
        guard let thumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
            return data
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            return data
        }
        CGImageDestinationAddImage(dest, thumb, nil)
        guard CGImageDestinationFinalize(dest) else { return data }
        return out as Data
    }
}
