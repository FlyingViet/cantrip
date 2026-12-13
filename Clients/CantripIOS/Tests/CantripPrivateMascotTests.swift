import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import XCTest
@testable import Hermes

@MainActor
final class CantripPrivateMascotTests: XCTestCase {
    private let revision = String(repeating: "a", count: 64)

    private func png(_ size: Int = 16, red: CGFloat = 0.6) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.setFillColor(CGColor(red: red, green: 0.3, blue: 0.8, alpha: 1))
        context.fill(CGRect(x: 0, y: 0, width: size, height: size))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func payload(revision: String? = nil, size: Int = 16) throws -> CantripPrivateMascot.Payload {
        try .init(version: 1, revision: revision ?? self.revision, sparkX: 0.8, sparkY: 0.6,
                  portrait: png(size), blink: png(size, red: 0.1))
    }

    private func waitFor(_ predicate: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(2)
        while !predicate(), Date() < deadline {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertTrue(predicate())
    }

    func testPayloadChecksRevisionDimensionsAndPNG() throws {
        let valid = try payload()
        let pack = try CantripPrivateMascot(valid, revision: revision)
        XCTAssertEqual(pack.portrait.width, 16)
        XCTAssertThrowsError(try CantripPrivateMascot(valid, revision: String(repeating: "b", count: 64)))
        XCTAssertThrowsError(try CantripPrivateMascot(payload(size: 1025), revision: revision))
        let invalid = CantripPrivateMascot.Payload(
            version: 1, revision: revision, sparkX: 0.8, sparkY: 0.6,
            portrait: Data("not PNG".utf8), blink: valid.blink
        )
        XCTAssertThrowsError(try CantripPrivateMascot(invalid, revision: revision))
    }

    func testStoreLoadsOnceAndRemovalDropsArtwork() async throws {
        let store = CantripPrivateMascotStore()
        let value = try payload()
        var loads = 0
        let load: @MainActor (String) async throws -> CantripPrivateMascot.Payload = { _ in
            loads += 1
            return value
        }
        store.update(revision: revision, load: load)
        try await waitFor { store.pack != nil }
        store.update(revision: revision, load: load)
        await Task.yield()
        XCTAssertEqual(loads, 1)
        store.update(revision: nil, load: load)
        XCTAssertNil(store.pack)
        XCTAssertNil(store.error)
    }

    func testServerSwitchDiscardsLateArtwork() async throws {
        let store = CantripPrivateMascotStore()
        let value = try payload()
        var pending: CheckedContinuation<CantripPrivateMascot.Payload, Never>?
        store.update(revision: revision) { _ in
            await withCheckedContinuation { pending = $0 }
        }
        try await waitFor { pending != nil }
        store.reset()
        pending?.resume(returning: value)
        for _ in 0..<10 { await Task.yield() }
        XCTAssertNil(store.pack)
        XCTAssertNil(store.error)
    }

    func testFailuresAreVisibleAndThrottledButNewRevisionCanLoad() async throws {
        let store = CantripPrivateMascotStore()
        var loads = 0
        let fail: @MainActor (String) async throws -> CantripPrivateMascot.Payload = { _ in
            loads += 1
            throw CantripRemoteError.invalidResponse
        }
        store.update(revision: revision, load: fail)
        try await waitFor { store.error != nil }
        store.update(revision: revision, load: fail)
        await Task.yield()
        XCTAssertEqual(loads, 1)
        let newer = String(repeating: "b", count: 64)
        let value = try payload(revision: newer)
        store.update(revision: newer) { _ in value }
        try await waitFor { store.pack?.revision == newer }
        XCTAssertNil(store.error)
        store.update(revision: nil, hostError: "Repair the mascot pack.") { _ in value }
        XCTAssertNil(store.pack)
        XCTAssertEqual(store.error, "Repair the mascot pack.")
    }

    func testReducedMotionIsStillAndLivePoseBlinksAndCelebrates() {
        typealias Pose = CantripPrivateMascotRenderer.Pose
        let still = Pose(mood: .thinking, time: 0, motion: false, celebration: nil)
        XCTAssertEqual(still, Pose(mood: .thinking, time: 4.7, motion: false, celebration: 0.3))
        XCTAssertFalse(still.closedEyes)
        XCTAssertTrue(Pose(mood: .idle, time: 4.7, motion: true, celebration: nil).closedEyes)
        XCTAssertFalse(Pose(mood: .idle, time: 1, motion: true, celebration: nil).closedEyes)
        XCTAssertTrue(Pose(mood: .sleeping, time: 1, motion: false, celebration: nil).closedEyes)
        XCTAssertGreaterThan(Pose(mood: .idle, time: 1, motion: true, celebration: 0.3).hop, 0)
    }

    private func cutoutPNG(_ size: Int = 32, red: CGFloat = 0.2, green: CGFloat = 0.85, blue: CGFloat = 0.4) throws -> Data {
        let context = try XCTUnwrap(CGContext(
            data: nil, width: size, height: size, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        context.clear(CGRect(x: 0, y: 0, width: size, height: size))
        context.setFillColor(CGColor(red: red, green: green, blue: blue, alpha: 1))
        context.fillEllipse(in: CGRect(x: size / 4, y: size / 4, width: size / 2, height: size / 2))
        let data = NSMutableData()
        let destination = try XCTUnwrap(CGImageDestinationCreateWithData(data, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(destination, try XCTUnwrap(context.makeImage()), nil)
        XCTAssertTrue(CGImageDestinationFinalize(destination))
        return data as Data
    }

    private func renderPixels(_ view: some View, scale: CGFloat = 2) throws -> (width: Int, height: Int, pixels: [UInt8]) {
        let renderer = ImageRenderer(content: view)
        renderer.scale = scale
        let image = try XCTUnwrap(renderer.cgImage)
        let w = image.width, h = image.height
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        return (w, h, pixels)
    }

    func testPrivateFramesRenderInExistingMascotView() throws {
        let pack = try CantripPrivateMascot(payload(), revision: revision)
        for mood in [CantripMascotMood.idle, .thinking, .sleeping] {
            let renderer = ImageRenderer(
                content: CantripMascotView(mood: mood, size: 88, frameTime: 1)
                    .environment(\.cantripPrivateMascot, pack)
            )
            XCTAssertNotNil(renderer.cgImage)
        }
    }

    func testTransparentThinkingMascotHasZeroBackgroundAcrossAllOutfitsAndColorSchemes() throws {
        let defaults = UserDefaults.standard
        let originalPersonalEnabled = defaults.object(forKey: CantripPrivateMascot.enabledKey)
        defaults.set(true, forKey: CantripPrivateMascot.enabledKey)
        defer {
            if let originalPersonalEnabled {
                defaults.set(originalPersonalEnabled, forKey: CantripPrivateMascot.enabledKey)
            } else {
                defaults.removeObject(forKey: CantripPrivateMascot.enabledKey)
            }
        }
        let cutout = try cutoutPNG(48, red: 0.15, green: 0.85, blue: 0.55)
        let personalPack = try CantripPrivateMascot(
            .init(version: 1, revision: revision, sparkX: 0.8, sparkY: 0.2, portrait: cutout, blink: cutout),
            revision: revision
        )
        let customVector = CantripHostMascotSummary(
            id: "ember-fox", title: "Ember Fox", summary: "Custom host vector",
            kind: "vector", builtIn: false, revision: "v1", aspectMode: "square",
            sparkX: 0.5, sparkY: 0.25,
            palette: CantripHostMascotPalette(
                bgTop: "#330000", bgBottom: "#110000", primary: "#FF3322", secondary: "#AA1100",
                accent: "#FFCC00", eye: "#FFCC00", cheek: "#FF88AA", ink: "#1A0505"
            ),
            vectorSpec: .luma, availableStates: ["idle", "thinking"], prompt: nil
        )
        let spritePayload = CantripHostMascotPackPayload(
            version: 2, id: "jade-bot", title: "Jade Bot", summary: "Custom host sprite",
            kind: "sprite", builtIn: false, revision: "s1", aspectMode: "square",
            sparkX: 0.5, sparkY: 0.25, palette: .luma, vectorSpec: nil,
            frames: ["idle": cutout, "thinking": cutout], prompt: nil
        )
        let decodedSprite = try XCTUnwrap(CantripDecodedSpriteMascot(payload: spritePayload))

        for scheme in [ColorScheme.light, .dark] {
            for outfit in CantripMascotOutfit.allCases {
                let (w, h, px) = try renderPixels(
                    CantripMascotView(mood: .thinking, outfit: outfit, size: 44, frameTime: 1, usesPersonal: false, showsBackground: false)
                        .environment(\.colorScheme, scheme)
                )
                for (cx, cy) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
                    XCTAssertEqual(px[(cy * w + cx) * 4 + 3], 0, "\(outfit) \(scheme) corner (\(cx),\(cy)) must have zero background alpha")
                }
                XCTAssertTrue(stride(from: 3, to: px.count, by: 4).contains { px[$0] > 200 }, "\(outfit) \(scheme) must render visible mascot pixels")
            }

            if let previewDir = ProcessInfo.processInfo.environment["CANTRIP_THINKING_PREVIEW_DIR"], !previewDir.isEmpty {
                let dirURL = URL(fileURLWithPath: previewDir, isDirectory: true)
                try FileManager.default.createDirectory(at: dirURL, withIntermediateDirectories: true)
                let label = scheme == .dark ? "dark" : "light"
                let sheet = VStack(alignment: .leading, spacing: 14) {
                    Text("Transparent Thinking Mascot (\(label))")
                        .font(.headline)
                    ForEach(CantripMascotOutfit.allCases) { outfit in
                        HStack(spacing: 12) {
                            Text(outfit.title).font(.caption.weight(.semibold)).frame(width: 84, alignment: .leading)
                            CantripMascotView(mood: .thinking, outfit: outfit, size: 18, frameTime: 1, usesPersonal: false, showsBackground: false)
                            CantripMascotView(mood: .thinking, outfit: outfit, size: 22, frameTime: 1, usesPersonal: false, showsBackground: false)
                            CantripMascotView(mood: .thinking, outfit: outfit, size: 28, frameTime: 1, usesPersonal: false, showsBackground: false)
                            CantripMascotView(mood: .thinking, outfit: outfit, size: 48, frameTime: 1, usesPersonal: false, showsBackground: false)
                            HStack(spacing: 8) {
                                CantripMascotView(mood: .thinking, outfit: outfit, size: 22, frameTime: 1, usesPersonal: false, showsBackground: false)
                                Text("Cantrip is working…").font(.callout).foregroundStyle(.secondary)
                            }
                        }
                    }
                    HStack(spacing: 12) {
                        Text("Custom/Private").font(.caption.weight(.semibold)).frame(width: 84, alignment: .leading)
                        CantripMascotView(mood: .thinking, size: 32, frameTime: 1, usesPersonal: false, showsBackground: false, dynamicPreview: customVector)
                        CantripMascotView(mood: .thinking, size: 32, frameTime: 1, usesPersonal: false, showsBackground: false, dynamicPreviewSprite: decodedSprite)
                        CantripMascotView(mood: .thinking, size: 32, frameTime: 1, showsBackground: false)
                            .environment(\.cantripPrivateMascot, personalPack)
                    }
                }
                .padding(20)
                .background(scheme == .dark ? Color(red: 0.08, green: 0.085, blue: 0.105) : Color.white)
                .environment(\.colorScheme, scheme)
                let sheetRenderer = ImageRenderer(content: sheet)
                sheetRenderer.scale = 2
                if let cg = sheetRenderer.cgImage {
                    let out = NSMutableData()
                    if let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) {
                        CGImageDestinationAddImage(dest, cg, nil)
                        if CGImageDestinationFinalize(dest) {
                            try (out as Data).write(to: dirURL.appendingPathComponent("thinking-mascot-\(label).png"))
                        }
                    }
                }
            }

            // Personal mascot transparent thinking render
            let (pw, ph, ppx) = try renderPixels(
                CantripMascotView(mood: .thinking, size: 44, frameTime: 1, showsBackground: false)
                    .environment(\.cantripPrivateMascot, personalPack)
                    .environment(\.colorScheme, scheme)
            )
            XCTAssertEqual(ppx[3], 0, "Personal mascot \(scheme) top-left corner must be transparent")
            XCTAssertEqual(ppx[((ph - 1) * pw + (pw - 1)) * 4 + 3], 0, "Personal mascot \(scheme) bottom-right corner must be transparent")
            XCTAssertTrue(stride(from: 3, to: ppx.count, by: 4).contains { ppx[$0] > 200 })

            // Custom host vector transparent thinking render
            let (vw, vh, vpx) = try renderPixels(
                CantripMascotView(mood: .thinking, size: 44, frameTime: 1, usesPersonal: false, showsBackground: false, dynamicPreview: customVector)
                    .environment(\.colorScheme, scheme)
            )
            XCTAssertEqual(vpx[3], 0, "Custom vector \(scheme) top-left corner must be transparent")
            XCTAssertEqual(vpx[((vh - 1) * vw + (vw - 1)) * 4 + 3], 0)
            XCTAssertTrue(stride(from: 3, to: vpx.count, by: 4).contains { vpx[$0] > 200 })

            // Custom host sprite transparent thinking render
            let (sw, sh, spx) = try renderPixels(
                CantripMascotView(mood: .thinking, size: 44, frameTime: 1, usesPersonal: false, showsBackground: false, dynamicPreviewSprite: decodedSprite)
                    .environment(\.colorScheme, scheme)
            )
            XCTAssertEqual(spx[3], 0, "Custom sprite \(scheme) top-left corner must be transparent")
            XCTAssertEqual(spx[((sh - 1) * sw + (sw - 1)) * 4 + 3], 0)
            XCTAssertTrue(stride(from: 3, to: spx.count, by: 4).contains { spx[$0] > 200 })
        }
    }

    func testThinkingViewIsolatesPrivateLocalFromCustomHostMascot() async throws {
        let suiteName = "cantrip.thinking.isolation.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let customVector = CantripHostMascotSummary(
            id: "crimson-host", title: "Crimson Host", summary: "Bright crimson host mascot",
            kind: "vector", builtIn: false, revision: "rev-crimson", aspectMode: "square",
            sparkX: 0.5, sparkY: 0.25,
            palette: CantripHostMascotPalette(
                bgTop: "#330000", bgBottom: "#000000", primary: "#FF1111", secondary: "#CC0000",
                accent: "#FFDD00", eye: "#FFDD00", cheek: "#FF5555", ink: "#110000"
            ),
            vectorSpec: .luma, availableStates: ["idle", "thinking"], prompt: nil
        )
        let store = CantripHostMascotStore(defaults: defaults)
        store.fetchCatalog = {
            CantripHostMascotCatalog(
                profile: CantripHostMascotProfile(name: "Pip", activeMascotID: "crimson-host", updatedAt: 1, revision: "p1"),
                catalogRevision: "c1",
                packs: [.lumaSummary, customVector]
            )
        }
        await store.refreshNow()

        let greenCutout = try cutoutPNG(48, red: 0.05, green: 0.92, blue: 0.25)
        let privatePack = try CantripPrivateMascot(
            .init(version: 1, revision: revision, sparkX: 0.8, sparkY: 0.2, portrait: greenCutout, blink: greenCutout),
            revision: revision
        )

        let normal = try renderPixels(
            ThinkingView(size: 44, isLocalPrivate: false, frameTime: 1)
                .cantripHostMascot(store)
                .environment(\.cantripPrivateMascot, privatePack)
        )
        let privateWithPack = try renderPixels(
            ThinkingView(size: 44, isLocalPrivate: true, frameTime: 1)
                .cantripHostMascot(store)
                .environment(\.cantripPrivateMascot, privatePack)
        )
        let privateWithoutPack = try renderPixels(
            ThinkingView(size: 44, isLocalPrivate: true, frameTime: 1)
                .cantripHostMascot(store)
        )

        // All three have fully transparent corners (no background circle, border, or shadow)
        for sample in [normal, privateWithPack, privateWithoutPack] {
            XCTAssertEqual(sample.pixels[3], 0, "ThinkingView corner must be fully transparent")
            XCTAssertTrue(stride(from: 3, to: sample.pixels.count, by: 4).contains { sample.pixels[$0] > 200 })
        }

        // Custom host mascot never leaks into Private Local (with or without a privateMascot pack)
        XCTAssertNotEqual(normal.pixels, privateWithPack.pixels, "Private Local with privateMascot must not render custom hostMascot")
        XCTAssertNotEqual(normal.pixels, privateWithoutPack.pixels, "Private Local without privateMascot must fall back to built-in mascot, never custom hostMascot")
        XCTAssertNotEqual(privateWithPack.pixels, privateWithoutPack.pixels, "Private Local with privateMascot should render privateMascot rather than built-in fallback")
    }
}
