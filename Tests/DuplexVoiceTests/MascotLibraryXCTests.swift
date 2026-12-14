import CryptoKit
import Foundation
import ImageIO
import SwiftUI
import UniformTypeIdentifiers
import WebKit
import XCTest
@testable import Cantrip

@MainActor
final class MascotLibraryXCTests: XCTestCase {
    private func makeTestPNG(width: Int = 64, height: Int = 64, r: CGFloat = 0.4, g: CGFloat = 0.8, b: CGFloat = 0.9) throws -> Data {
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw NSError(domain: "MascotLibraryXCTests", code: 1)
        }
        ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
        ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
        guard let image = ctx.makeImage() else {
            throw NSError(domain: "MascotLibraryXCTests", code: 2)
        }
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw NSError(domain: "MascotLibraryXCTests", code: 3)
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw NSError(domain: "MascotLibraryXCTests", code: 4)
        }
        return out as Data
    }

    private func pickFreePort() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { close(fd) }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        addr.sin_port = 0
        let bound = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bound, 0)
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        return UInt16(bigEndian: addr.sin_port)
    }

    func testMascotLibraryProfileGenerationSpriteInstallAndVoicePromptName() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mascot-lib-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let privateDir = tmp.appendingPathComponent("PrivateMascot", isDirectory: true)
        let mascotsDir = tmp.appendingPathComponent("Mascots", isDirectory: true)
        let library = MascotLibrary(rootDirectory: mascotsDir, privateMascotStore: PrivateMascot.Store(directory: privateDir))

        // 1. Default profile & Concept C "luma" built-in
        let initial = library.catalog()
        XCTAssertEqual(initial.profile.name, "Pip")
        XCTAssertEqual(initial.profile.activeMascotID, "luma")
        XCTAssertTrue(initial.packs.contains(where: { $0.id == "luma" && $0.vectorSpec?.archetype == "spiritFox" }))

        // 2. Rename & verify sanitization + persistence + voice system prompt propagation
        let renamed = try library.updateProfile(name: "  Luma\nFox  ")
        XCTAssertEqual(renamed.name, "Luma Fox")
        let reloaded = MascotLibrary(rootDirectory: mascotsDir, privateMascotStore: PrivateMascot.Store(directory: privateDir))
        XCTAssertEqual(reloaded.profile().name, "Luma Fox")
        let prompt = CantripDuplexVoiceBrain.buildSystemPrompt(seed: DuplexVoiceBrainSeed(delegationKind: "watch", mascotName: renamed.name))
        XCTAssertTrue(prompt.contains("Luma Fox"), "Voice system prompt must carry the host-synced mascot name")

        // 3. Dynamic prompt-to-mascot vector generation (hot-loadable without app reinstall)
        let generated = try library.generatePack(prompt: "golden cosmic owl with emerald eyes and crown", activate: true)
        XCTAssertEqual(generated.kind, "vector")
        XCTAssertEqual(generated.vectorSpec?.archetype, "owl")
        XCTAssertEqual(generated.vectorSpec?.accessory, "crown")
        XCTAssertEqual(library.profile().activeMascotID, generated.id)

        // 4. Custom multi-state sprite pack upload + downscaling for Watch
        let idlePNG = try makeTestPNG(width: 512, height: 640, r: 0.3, g: 0.8, b: 0.9)
        let blinkPNG = try makeTestPNG(width: 512, height: 640, r: 0.2, g: 0.5, b: 0.8)
        let spriteManifest = MascotLibrary.PackManifest(
            version: 2, id: "frost-kit", title: "Frost Kit", summary: "Tall Watch sprite pack",
            kind: "sprite", aspectMode: "fullscreen", sparkX: 0.5, sparkY: 0.25,
            palette: .luma, vectorSpec: nil, frames: nil, prompt: nil, createdAt: nil
        )
        let installed = try library.installPack(manifest: spriteManifest, frames: ["idle": idlePNG, "blink": blinkPNG], activate: true)
        XCTAssertEqual(installed.id, "frost-kit")
        XCTAssertEqual(installed.availableStates, ["idle", "blink"])

        let watchPayload = try library.packPayload(id: "frost-kit", maxDimension: 320)
        let scaledIdle = try XCTUnwrap(watchPayload.frames["idle"])
        let src = try XCTUnwrap(CGImageSourceCreateWithData(scaledIdle as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        XCTAssertLessThanOrEqual(props[kCGImagePropertyPixelHeight] as? Int ?? 999, 320)

        // 5. Deleting active custom pack resets activeMascotID back to "luma"
        try library.deletePack(id: "frost-kit")
        XCTAssertEqual(library.profile().activeMascotID, "luma")
        XCTAssertThrowsError(try library.deletePack(id: "luma"))
    }

    func testMascotEndpointsAndWatchFunnelSyncOverHTTPAndVoiceOnlyPort() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mascot-http-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let library = MascotLibrary(
            rootDirectory: tmp.appendingPathComponent("Mascots", isDirectory: true),
            privateMascotStore: PrivateMascot.Store(directory: tmp.appendingPathComponent("PrivateMascot", isDirectory: true))
        )
        let watchKey = P256.Signing.PrivateKey()
        let watchRegistryFile = tmp.appendingPathComponent("watch-devices.json")
        let watchRegistry = WatchDeviceRegistry(file: watchRegistryFile)
        let device = try watchRegistry.register(
            name: "Test Watch Ultra",
            publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
        ).device

        let manager = SessionManager()
        let token = "mascot-sync-token-1234567890123456"
        let server = RemoteControlServer(manager: manager, watchDevices: watchRegistry)
        server.advertisesLANService = false
        server.mascotLibrary = library

        let mainPort = Int(try pickFreePort())
        let voicePort = Int(try pickFreePort())
        server.start(port: mainPort, token: token, servesLAN: false)
        try server.startVoiceListener(port: voicePort)
        defer {
            server.stopVoiceListener()
            server.stop()
        }
        try await Task.sleep(for: .milliseconds(150))

        let http = URLSession(configuration: .ephemeral)
        func pairedRequest(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(mainPort)\(path)")!)
            req.httpMethod = method
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            if let body {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = try JSONSerialization.data(withJSONObject: body)
            }
            let (data, resp) = try await http.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, obj)
        }

        func watchSignedRequest(_ method: String, _ path: String, body: [String: Any]? = nil) async throws -> (Int, [String: Any]) {
            let bodyData = try body.map { try JSONSerialization.data(withJSONObject: $0) } ?? Data()
            let time = String(Int(Date().timeIntervalSince1970))
            let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
            let canonical = DeviceSignature.canonical(method: method, target: path, time: time, nonce: nonce, body: bodyData)
            let sig = try watchKey.signature(for: Data(canonical.utf8)).derRepresentation.base64EncodedString()
            let headers = [
                DeviceSignature.deviceHeader: device.id.uuidString,
                DeviceSignature.timeHeader: time,
                DeviceSignature.nonceHeader: nonce,
                DeviceSignature.signatureHeader: sig,
            ]
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(voicePort)\(path)")!)
            req.httpMethod = method
            for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
            if !bodyData.isEmpty {
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.httpBody = bodyData
            }
            let (data, resp) = try await http.data(for: req)
            let obj = (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, obj)
        }

        // 1. Paired client generates a new dynamic mascot (instant vector mode) and renames mascot on host
        let (genCode, genBody) = try await pairedRequest("POST", "/api/v1/mascots/generate", body: [
            "prompt": "ember fox spirit with glowing crown",
            "title": "Ember Kit",
            "mode": "instant",
            "activate": true,
        ])
        XCTAssertEqual(genCode, 200)
        XCTAssertEqual(genBody["generator"] as? String, "vector-fallback")
        let genPack = try XCTUnwrap(genBody["pack"] as? [String: Any])
        let genID = try XCTUnwrap(genPack["id"] as? String)
        let genRev = try XCTUnwrap(genPack["revision"] as? String)

        let (profCode, profBody) = try await pairedRequest("PUT", "/api/v1/mascots/profile", body: ["name": "Kitsune"])
        XCTAssertEqual(profCode, 200)
        XCTAssertEqual((profBody["profile"] as? [String: Any])?["name"] as? String, "Kitsune")

        // 2. /api/v1/sessions advertises synced mascotProfile + catalogRevision
        let (sessCode, sessBody) = try await pairedRequest("GET", "/api/v1/sessions")
        XCTAssertEqual(sessCode, 200)
        XCTAssertEqual((sessBody["mascotProfile"] as? [String: Any])?["name"] as? String, "Kitsune")
        XCTAssertEqual((sessBody["mascotProfile"] as? [String: Any])?["activeMascotID"] as? String, genID)
        XCTAssertNotNil(sessBody["mascotCatalogRevision"] as? String)

        // 3. Watch over :8799 voice-only listener reads synced name & hot-loads newly generated mascot pack!
        let (cfgCode, cfgBody) = try await watchSignedRequest("GET", "/api/v1/voice/config")
        XCTAssertEqual(cfgCode, 200)
        let watchMascot = try XCTUnwrap(cfgBody["mascot"] as? [String: Any])
        XCTAssertEqual(watchMascot["name"] as? String, "Kitsune")
        XCTAssertEqual(watchMascot["activeMascotID"] as? String, genID)

        let (catCode, catBody) = try await watchSignedRequest("GET", "/api/v1/voice/mascots")
        XCTAssertEqual(catCode, 200)
        let packs = try XCTUnwrap(catBody["packs"] as? [[String: Any]])
        XCTAssertTrue(packs.contains(where: { ($0["id"] as? String) == genID }))

        let (packCode, packBody) = try await watchSignedRequest("GET", "/api/v1/voice/mascots/\(genID)?revision=\(genRev)")
        XCTAssertEqual(packCode, 200)
        XCTAssertEqual(packBody["title"] as? String, "Ember Kit")
        XCTAssertEqual((packBody["vectorSpec"] as? [String: Any])?["archetype"] as? String, "spiritFox")

        // 4. Watch can also rename/switch mascot back to Mac host over :8799
        let (watchPutCode, _) = try await watchSignedRequest("PUT", "/api/v1/voice/mascots/profile", body: ["name": "Luma"])
        XCTAssertEqual(watchPutCode, 200)
        XCTAssertEqual(library.profile().name, "Luma")

        // 5. Least-privilege scoping on :8799: Watch cannot delete or generate over Funnel, nor hit /api/v1/sessions
        let (forbidGen, _) = try await watchSignedRequest("POST", "/api/v1/voice/mascots/generate", body: ["prompt": "test"])
        XCTAssertEqual(forbidGen, 403)
        let (forbidDel, _) = try await watchSignedRequest("DELETE", "/api/v1/voice/mascots/\(genID)")
        XCTAssertEqual(forbidDel, 403)
        let (notFoundSessions, _) = try await watchSignedRequest("GET", "/api/v1/sessions")
        XCTAssertEqual(notFoundSessions, 404)
    }

    // MARK: - Bespoke SVG sanitizer, 6-state WKWebView rasterizer, LLM generator & Image Importer

    private let sample6StateSVG = """
    <svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 512 640" width="512" height="640">
      <defs>
        <linearGradient id="bodyGrad" x1="0" y1="0" x2="0" y2="1">
          <stop offset="0%" stop-color="#FF8A65"/>
          <stop offset="100%" stop-color="#D84315"/>
        </linearGradient>
      </defs>
      <g id="character-base">
        <ellipse cx="256" cy="390" rx="135" ry="150" fill="url(#bodyGrad)" stroke="#23182A" stroke-width="10"/>
        <circle cx="256" cy="245" r="115" fill="url(#bodyGrad)" stroke="#23182A" stroke-width="10"/>
        <path d="M168 178 L148 92 L222 145 Z" fill="#FFAB91" stroke="#23182A" stroke-width="8"/>
        <path d="M344 178 L364 92 L290 145 Z" fill="#FFAB91" stroke="#23182A" stroke-width="8"/>
        <rect x="206" y="458" width="100" height="58" rx="18" fill="#FFF3E0" stroke="#23182A" stroke-width="7"/>
      </g>
      <g id="state-idle">
        <circle cx="212" cy="242" r="18" fill="#181224"/>
        <circle cx="300" cy="242" r="18" fill="#181224"/>
        <circle cx="218" cy="236" r="6" fill="#FFFFFF"/>
        <circle cx="306" cy="236" r="6" fill="#FFFFFF"/>
        <path d="M236 286 Q256 304 276 286" fill="none" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
      </g>
      <g id="state-blink">
        <path d="M194 244 Q212 256 230 244" fill="none" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
        <path d="M282 244 Q300 256 318 244" fill="none" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
        <path d="M238 286 Q256 300 274 286" fill="none" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
      </g>
      <g id="state-listening">
        <circle cx="212" cy="238" r="22" fill="#00E5FF"/>
        <circle cx="300" cy="238" r="22" fill="#00E5FF"/>
        <circle cx="212" cy="238" r="11" fill="#181224"/>
        <circle cx="300" cy="238" r="11" fill="#181224"/>
        <circle cx="256" cy="292" r="10" fill="#181224"/>
      </g>
      <g id="state-thinking">
        <circle cx="206" cy="232" r="16" fill="#181224"/>
        <circle cx="294" cy="232" r="16" fill="#181224"/>
        <circle cx="366" cy="144" r="16" fill="#FFD54F"/>
        <circle cx="394" cy="112" r="10" fill="#FFD54F"/>
        <line x1="238" y1="288" x2="274" y2="284" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
      </g>
      <g id="state-speaking">
        <circle cx="212" cy="240" r="18" fill="#181224"/>
        <circle cx="300" cy="240" r="18" fill="#181224"/>
        <ellipse cx="256" cy="296" rx="26" ry="20" fill="#C62828" stroke="#181224" stroke-width="6"/>
      </g>
      <g id="state-sleeping">
        <path d="M194 248 Q212 238 230 248" fill="none" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
        <path d="M282 248 Q300 238 318 248" fill="none" stroke="#181224" stroke-width="7" stroke-linecap="round"/>
        <circle cx="256" cy="292" r="7" fill="#181224"/>
        <circle cx="368" cy="156" r="12" fill="#90CAF9"/>
      </g>
    </svg>
    """

    private func cornerAlpha(of pngData: Data) throws -> UInt8 {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let img = try XCTUnwrap(CGImageSourceCreateImageAtIndex(src, 0, nil))
        var rgba = [UInt8](repeating: 0, count: 4)
        let ctx = try XCTUnwrap(CGContext(
            data: &rgba, width: 1, height: 1, bitsPerComponent: 8, bytesPerRow: 4,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.clear(CGRect(x: 0, y: 0, width: 1, height: 1))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: img.width, height: img.height))
        return rgba[3]
    }

    private func pngDimensions(of pngData: Data) throws -> (Int, Int) {
        let src = try XCTUnwrap(CGImageSourceCreateWithData(pngData as CFData, nil))
        let props = try XCTUnwrap(CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])
        return (props[kCGImagePropertyPixelWidth] as? Int ?? 0, props[kCGImagePropertyPixelHeight] as? Int ?? 0)
    }

    func testSVGSanitizerSecurityAndStateDetection() throws {
        // Reject script, foreignObject, image, javascript:, external URLs, and invalid SVG
        let dangerousPayloads = [
            "<svg viewBox=\"0 0 512 640\"><script>alert(1)</script><circle cx=\"256\" cy=\"256\" r=\"40\"/></svg>",
            "<svg viewBox=\"0 0 512 640\"><foreignObject width=\"100\" height=\"100\"><body/></foreignObject></svg>",
            "<svg viewBox=\"0 0 512 640\"><image href=\"https://example.com/a.png\" width=\"100\" height=\"100\"/></svg>",
            "<svg viewBox=\"0 0 512 640\"><a href=\"javascript:alert(1)\"><circle cx=\"256\" cy=\"256\" r=\"40\"/></a></svg>",
            "<svg viewBox=\"0 0 512 640\"><path d=\"M0 0\" fill=\"url(http://evil/x)\"/></svg>",
            "not even an svg",
        ]
        for payload in dangerousPayloads {
            XCTAssertThrowsError(try MascotSVGSanitizer.parseModelOutput(payload), "Must reject: \(payload)")
        }
        // Inline DOM event handlers (onload=, onclick=, etc.) are cleanly stripped
        let stripped = try MascotSVGSanitizer.parseModelOutput(
            "<svg viewBox=\"0 0 512 640\"><circle cx=\"256\" cy=\"256\" r=\"40\" onload=\"fetch('https://evil')\"/></svg>"
        )
        XCTAssertFalse(stripped.svg.lowercased().contains("onload"))

        // Accept fenced JSON design payload and extract all 6 states
        let jsonDict: [String: Any] = [
            "title": "Ramen Cat",
            "summary": "Cyberpunk tabby eating ramen",
            "sparkX": 0.5,
            "sparkY": 0.2,
            "palette": [
                "bgTop": "#1E1432", "bgBottom": "#090612",
                "primary": "#FF8A65", "secondary": "#D84315",
                "accent": "#00E5FF", "eye": "#00E5FF",
                "cheek": "#FF80AB", "ink": "#181224",
            ],
            "svg": sample6StateSVG,
        ]
        let jsonString = String(data: try JSONSerialization.data(withJSONObject: jsonDict), encoding: .utf8)!
        let design = try MascotSVGSanitizer.parseModelOutput("```json\n\(jsonString)\n```")
        XCTAssertEqual(design.title, "Ramen Cat")
        XCTAssertEqual(design.presentStates, ["idle", "blink", "listening", "thinking", "speaking", "sleeping"])
        XCTAssertEqual(design.palette?.accent, "#00E5FF")
        XCTAssertTrue(design.svg.contains("<svg"))

        let html = MascotSVGSanitizer.stateHTML(svg: design.svg, activeState: "speaking", width: 512, height: 640)
        XCTAssertTrue(html.contains("default-src 'none'"))
        XCTAssertTrue(html.contains("#state-speaking { display: inline !important; }"))
        XCTAssertFalse(html.contains("[id^=\"state-\"]"), "Must not use wildcard prefix selector that hides state-base/state-body wrappers")
        XCTAssertTrue(html.contains("#state-idle"))

        // Prompt must not hardcode Luma's dark indigo hex or fox/hoodie bias
        let designPrompt = MascotGenerator.buildDesignPrompt(prompt: "retro yellow cassette tape", style: .retro)
        XCTAssertFalse(designPrompt.system.contains("#1B2238"))
        XCTAssertFalse(designPrompt.system.lowercased().contains("plush hoodie"))
    }

    func testStateBaseGroupIsNotHiddenByStateCSS() async throws {
        // Regression test: an LLM wrapping the shared body in id="state-base" must NOT render blank!
        let stateBaseSVG = sample6StateSVG.replacingOccurrences(of: "id=\"character-base\"", with: "id=\"state-base\"")
        let frames = try await MascotSVGRasterizer.rasterizeStates(svg: stateBaseSVG, states: ["idle", "speaking"])
        XCTAssertNotNil(frames["idle"])
        XCTAssertNotNil(frames["speaking"])
        XCTAssertNotEqual(frames["idle"], frames["speaking"])
    }

    func testGeneratorFailsOverToNextModelWhenFirstReturnsMalformedSVG() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mascot-failover-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let library = MascotLibrary(
            rootDirectory: tmp.appendingPathComponent("Mascots", isDirectory: true),
            privateMascotStore: PrivateMascot.Store(directory: tmp.appendingPathComponent("PrivateMascot", isDirectory: true))
        )

        let goodJSON = String(data: try JSONSerialization.data(withJSONObject: [
            "title": "Sunlit Bonsai",
            "summary": "Warm editorial ceramic bonsai tree",
            "sparkX": 0.5,
            "sparkY": 0.22,
            "palette": [
                "bgTop": "#3A2718", "bgBottom": "#140B06",
                "primary": "#58A65C", "secondary": "#C67C4E",
                "accent": "#F4C542", "eye": "#231810",
                "cheek": "#E88D67", "ink": "#1C130C",
            ],
            "svg": sample6StateSVG,
        ]), encoding: .utf8)!

        final class Counter: @unchecked Sendable { var calls = 0 }
        let counter = Counter()
        let generator = MascotGenerator()
        generator.oneShotRunnerFactory = { _ in
            FakeOneShot {
                counter.calls += 1
                if counter.calls == 1 {
                    return OneShotResult(text: "Sorry, I couldn't format JSON.", model: "first-model")
                }
                return OneShotResult(text: goodJSON, model: "second-model")
            }
        }

        let res = try await generator.generate(
            prompt: "warm ceramic bonsai tree", style: .editorial, mode: "ai", activate: true, library: library
        )
        XCTAssertEqual(res.generator, "llm-svg", "Must fail over to the next LLM instead of dropping straight to vector fallback")
        XCTAssertEqual(res.pack.kind, "sprite")
        XCTAssertEqual(res.pack.title, "Sunlit Bonsai")
        XCTAssertGreaterThanOrEqual(counter.calls, 2)
    }

    func testHeadlessWKWebView6StateSVGRasterization() async throws {
        let frames = try await MascotSVGRasterizer.rasterizeStates(
            svg: sample6StateSVG,
            states: MascotSVGSanitizer.stateOrder
        )
        XCTAssertEqual(Set(frames.keys), Set(MascotSVGSanitizer.stateOrder))
        for state in MascotSVGSanitizer.stateOrder {
            let png = try XCTUnwrap(frames[state], "Missing rasterized PNG for \(state)")
            let (w, h) = try pngDimensions(of: png)
            XCTAssertEqual(w, 512, "State \(state) width must normalize to 512")
            XCTAssertEqual(h, 640, "State \(state) height must normalize to 640")
            XCTAssertEqual(try cornerAlpha(of: png), 0, "State \(state) must preserve transparent background")
        }
        // Prove each state actually rendered differently (not identical copies)
        XCTAssertNotEqual(frames["idle"], frames["speaking"])
        XCTAssertNotEqual(frames["idle"], frames["sleeping"])
        XCTAssertNotEqual(frames["idle"], frames["listening"])
        XCTAssertNotEqual(frames["idle"], frames["thinking"])
        XCTAssertNotEqual(frames["idle"], frames["blink"])
    }

    private struct FakeOneShot: OneShotRunning {
        let handler: @Sendable () throws -> OneShotResult
        func run(_ prompt: OneShotPrompt, on target: OneShotTarget, timeout: TimeInterval) async throws -> OneShotResult {
            try handler()
        }
    }

    func testMockedLLMMascotGeneratorCreates6StateSpriteAndFallsBackCleanly() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mascot-gen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let library = MascotLibrary(
            rootDirectory: tmp.appendingPathComponent("Mascots", isDirectory: true),
            privateMascotStore: PrivateMascot.Store(directory: tmp.appendingPathComponent("PrivateMascot", isDirectory: true))
        )

        let payloadJSON = String(data: try JSONSerialization.data(withJSONObject: [
            "title": "Noodle Fox",
            "summary": "Custom bespoke ramen spirit",
            "sparkX": 0.5,
            "sparkY": 0.18,
            "palette": [
                "bgTop": "#1C1330", "bgBottom": "#090612",
                "primary": "#FF8A65", "secondary": "#D84315",
                "accent": "#00E5FF", "eye": "#00E5FF",
                "cheek": "#FF80AB", "ink": "#181224",
            ],
            "svg": sample6StateSVG,
        ]), encoding: .utf8)!

        let generator = MascotGenerator()
        generator.oneShotRunnerFactory = { _ in
            FakeOneShot { OneShotResult(text: payloadJSON, model: "fake-svg-designer-v1") }
        }

        let res = try await generator.generate(
            prompt: "cyberpunk ramen cat", style: .cyberpunk, mode: "ai", activate: true, library: library
        )
        XCTAssertEqual(res.generator, "llm-svg")
        XCTAssertNotNil(res.model)
        XCTAssertNil(res.fallbackReason)
        XCTAssertEqual(res.pack.kind, "sprite")
        XCTAssertEqual(Set(res.pack.availableStates), Set(MascotSVGSanitizer.stateOrder))
        XCTAssertEqual(library.profile().activeMascotID, res.pack.id)

        // Verify source.svg archived privately alongside frames
        let archivedSVG = tmp.appendingPathComponent("Mascots/\(res.pack.id)/source.svg")
        XCTAssertTrue(FileManager.default.fileExists(atPath: archivedSVG.path))

        // Verify failing LLM cleanly falls back to instant vector instead of crashing
        let failingGen = MascotGenerator()
        failingGen.oneShotRunnerFactory = { _ in
            FakeOneShot { throw OneShotError.failed("upstream unavailable") }
        }
        let fallback = try await failingGen.generate(
            prompt: "golden mechanical owl", style: .retro, mode: "ai", activate: true, library: library
        )
        XCTAssertEqual(fallback.generator, "vector-fallback")
        XCTAssertNotNil(fallback.fallbackReason)
        XCTAssertEqual(fallback.pack.kind, "vector")
        XCTAssertEqual(fallback.pack.vectorSpec?.archetype, "owl")
    }

    func testCustomImageImportHTTPAndWatchFunnelSync() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("mascot-import-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let library = MascotLibrary(
            rootDirectory: tmp.appendingPathComponent("Mascots", isDirectory: true),
            privateMascotStore: PrivateMascot.Store(directory: tmp.appendingPathComponent("PrivateMascot", isDirectory: true))
        )
        let watchKey = P256.Signing.PrivateKey()
        let watchRegistry = WatchDeviceRegistry(file: tmp.appendingPathComponent("watch-devices.json"))
        let device = try watchRegistry.register(
            name: "Test Watch Ultra",
            publicKey: watchKey.publicKey.x963Representation.base64EncodedString()
        ).device

        let server = RemoteControlServer(manager: SessionManager(), watchDevices: watchRegistry)
        server.advertisesLANService = false
        server.mascotLibrary = library

        let mainPort = Int(try pickFreePort())
        let voicePort = Int(try pickFreePort())
        let token = "mascot-import-token-123456789012"
        server.start(port: mainPort, token: token, servesLAN: false)
        try server.startVoiceListener(port: voicePort)
        defer {
            server.stopVoiceListener()
            server.stop()
        }
        try await Task.sleep(for: .milliseconds(150))

        // Build a synthetic PNG with a bright subject centered on a transparent canvas
        let colorSpace = CGColorSpaceCreateDeviceRGB()
        let ctx = try XCTUnwrap(CGContext(
            data: nil, width: 300, height: 300, bitsPerComponent: 8, bytesPerRow: 0,
            space: colorSpace, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ))
        ctx.setFillColor(CGColor(red: 0.12, green: 0.78, blue: 0.92, alpha: 1))
        ctx.fillEllipse(in: CGRect(x: 60, y: 60, width: 180, height: 180))
        let img = try XCTUnwrap(ctx.makeImage())
        let out = NSMutableData()
        let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
        CGImageDestinationAddImage(dest, img, nil)
        XCTAssertTrue(CGImageDestinationFinalize(dest))
        let rawPNG = out as Data

        let http = URLSession(configuration: .ephemeral)
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(mainPort)/api/v1/mascots/import")!)
        req.httpMethod = "POST"
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "image": rawPNG.base64EncodedString(),
            "title": "Cyan Orb",
            "removeBackground": false,
            "activate": true,
        ])
        let (respData, resp) = try await http.data(for: req)
        XCTAssertEqual((resp as? HTTPURLResponse)?.statusCode, 200)
        let body = try XCTUnwrap(try JSONSerialization.jsonObject(with: respData) as? [String: Any])
        let pack = try XCTUnwrap(body["pack"] as? [String: Any])
        let packID = try XCTUnwrap(pack["id"] as? String)
        let packRev = try XCTUnwrap(pack["revision"] as? String)
        XCTAssertEqual(pack["kind"] as? String, "sprite")
        XCTAssertEqual(pack["title"] as? String, "Cyan Orb")
        XCTAssertEqual(library.profile().activeMascotID, packID)

        // Watch downloads the imported sprite pack over :8799 downscaled to <= 320px!
        let path = "/api/v1/voice/mascots/\(packID)?revision=\(packRev)&maxDim=320"
        let time = String(Int(Date().timeIntervalSince1970))
        let nonce = UUID().uuidString.replacingOccurrences(of: "-", with: "")
        let canonical = DeviceSignature.canonical(method: "GET", target: path, time: time, nonce: nonce, body: Data())
        let sig = try watchKey.signature(for: Data(canonical.utf8)).derRepresentation.base64EncodedString()
        var wreq = URLRequest(url: URL(string: "http://127.0.0.1:\(voicePort)\(path)")!)
        wreq.setValue(device.id.uuidString, forHTTPHeaderField: DeviceSignature.deviceHeader)
        wreq.setValue(time, forHTTPHeaderField: DeviceSignature.timeHeader)
        wreq.setValue(nonce, forHTTPHeaderField: DeviceSignature.nonceHeader)
        wreq.setValue(sig, forHTTPHeaderField: DeviceSignature.signatureHeader)
        let (wData, wResp) = try await http.data(for: wreq)
        XCTAssertEqual((wResp as? HTTPURLResponse)?.statusCode, 200)
        let wObj = try XCTUnwrap(try JSONSerialization.jsonObject(with: wData) as? [String: Any])
        let wFrames = try XCTUnwrap(wObj["frames"] as? [String: String])
        let idleData = try XCTUnwrap(Data(base64Encoded: try XCTUnwrap(wFrames["idle"])))
        let (_, watchH) = try pngDimensions(of: idleData)
        XCTAssertLessThanOrEqual(watchH, 320)
        XCTAssertEqual(try cornerAlpha(of: idleData), 0)
    }

    func testLauncherMascotThinkingViewIsTransparentAndIsolatesPrivateLocal() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("launcher-think-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let mascotsDir = tmp.appendingPathComponent("Mascots", isDirectory: true)
        let privateDir = tmp.appendingPathComponent("PrivateMascot", isDirectory: true)
        let privateStore = PrivateMascot.Store(directory: privateDir)
        let library = MascotLibrary(rootDirectory: mascotsDir, privateMascotStore: privateStore)

        // Install a custom host sprite pack with a distinct centered transparent thinking cutout
        func makeCutoutPNG(r: CGFloat, g: CGFloat, b: CGFloat) throws -> Data {
            let ctx = try XCTUnwrap(CGContext(
                data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 0,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.clear(CGRect(x: 0, y: 0, width: 64, height: 64))
            ctx.setFillColor(CGColor(red: r, green: g, blue: b, alpha: 1))
            ctx.fillEllipse(in: CGRect(x: 16, y: 16, width: 32, height: 32))
            let img = try XCTUnwrap(ctx.makeImage())
            let out = NSMutableData()
            let dest = try XCTUnwrap(CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil))
            CGImageDestinationAddImage(dest, img, nil)
            XCTAssertTrue(CGImageDestinationFinalize(dest))
            return out as Data
        }

        let hostThinkingPNG = try makeCutoutPNG(r: 0.95, g: 0.15, b: 0.15)
        let hostIdlePNG = try makeCutoutPNG(r: 0.2, g: 0.2, b: 0.95)
        let manifest = MascotLibrary.PackManifest(
            version: 2, id: "crimson-sprite", title: "Crimson", summary: "Host sprite",
            kind: "sprite", aspectMode: "square", sparkX: 0.5, sparkY: 0.25,
            palette: .luma, vectorSpec: nil, frames: nil, prompt: nil, createdAt: nil
        )
        _ = try library.installPack(manifest: manifest, frames: ["idle": hostIdlePNG, "thinking": hostThinkingPNG], activate: true)

        // 1. Normal session resolves the active custom host sprite's thinking frame
        let normalArtwork = LauncherThinkingMascotArtwork.resolve(library: library, privateStore: privateStore, isLocalPrivate: false)
        guard case .sprite(let normalImage, nil) = normalArtwork else {
            return XCTFail("Expected host sprite artwork for normal session")
        }
        XCTAssertEqual(normalImage.width, 64)

        // 2. Private Local without a private mascot falls back to built-in vector (never leaking the custom host sprite)
        let privateFallback = LauncherThinkingMascotArtwork.resolve(library: library, privateStore: privateStore, isLocalPrivate: true)
        guard case .vector(let spec, _) = privateFallback else {
            return XCTFail("Private Local must not leak custom host sprite when no private mascot exists")
        }
        XCTAssertEqual(spec, .luma)

        // 3. Private Local with a private mascot resolves the private mascot (never the custom host sprite)
        try FileManager.default.createDirectory(at: privateDir, withIntermediateDirectories: true)
        try Data(#"{"version":1,"sparkX":0.8,"sparkY":0.2}"#.utf8).write(to: privateDir.appendingPathComponent("manifest.json"))
        let privatePNG = try makeCutoutPNG(r: 0.1, g: 0.9, b: 0.3)
        try privatePNG.write(to: privateDir.appendingPathComponent("portrait.png"))
        try privatePNG.write(to: privateDir.appendingPathComponent("blink.png"))

        let privateResolved = LauncherThinkingMascotArtwork.resolve(library: library, privateStore: privateStore, isLocalPrivate: true)
        guard case .sprite(_, let spark) = privateResolved else {
            return XCTFail("Private Local should use PrivateMascot when configured")
        }
        XCTAssertNotNil(spark)

        // 4. Rendered LauncherMascotThinkingView across artwork modes has transparent corners (alpha == 0) and visible mascot interior
        for art in [normalArtwork, privateFallback, privateResolved, .plush(outfit: "starryPlush"), .plush(outfit: "dinoHoodie"), .plush(outfit: "pandaKitty")] {
            let canvas = Canvas { ctx, size in
                LauncherMascotThinkingView.draw(art, in: &ctx, size: size, time: 1.0, motion: false)
            }
            .frame(width: 48, height: 48)
            let renderer = ImageRenderer(content: canvas)
            renderer.scale = 2
            let cg = try XCTUnwrap(renderer.cgImage)
            let w = cg.width, h = cg.height
            var pixels = [UInt8](repeating: 0, count: w * h * 4)
            let ctx = try XCTUnwrap(CGContext(
                data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
                space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            ))
            ctx.draw(cg, in: CGRect(x: 0, y: 0, width: w, height: h))
            for (cx, cy) in [(0, 0), (w - 1, 0), (0, h - 1), (w - 1, h - 1)] {
                XCTAssertEqual(pixels[(cy * w + cx) * 4 + 3], 0, "Corner (\(cx),\(cy)) must be fully transparent")
            }
            let hasVisible = stride(from: 3, to: pixels.count, by: 4).contains { pixels[$0] > 128 }
            XCTAssertTrue(hasVisible, "Thinking mascot must draw visible character pixels")
        }
    }

    func testRemoteWebThinkingMascotIndicatorInWKWebView() async throws {
        if ProcessInfo.processInfo.environment["CI"] != nil || ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] != nil {
            throw XCTSkip("Headless macOS CI VMs abort GPU-backed 2D Canvas inside WKWebView (InvalidTransition failed(deinit)); Web thinking mascot contract is verified on CI by make test-web-slash and full WKWebView pixel tests run locally.")
        }
        final class NavWaiter: NSObject, WKNavigationDelegate {
            var finished = false
            var error: Error?
            func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
                finished = true
            }
            func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
                self.error = error
            }
            func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
                self.error = error
            }
        }

        _ = NSApplication.shared
        let html = RemoteControlServer.webApp
        for sidebar in [false, true] {
            let config = WKWebViewConfiguration()
            config.websiteDataStore = .nonPersistent()
            if sidebar {
                let script = WKUserScript(
                    source: "window.cantripGateway = { sidebarLayout: true };",
                    injectionTime: .atDocumentStart,
                    forMainFrameOnly: true
                )
                config.userContentController.addUserScript(script)
            }
            let webView = WKWebView(frame: NSRect(x: 0, y: 0, width: 900, height: 640), configuration: config)
            let delegate = NavWaiter()
            webView.navigationDelegate = delegate
            let window = NSWindow(
                contentRect: webView.frame,
                styleMask: .borderless,
                backing: .buffered,
                defer: false
            )
            window.isReleasedWhenClosed = false
            window.contentView = webView
            defer {
                webView.navigationDelegate = nil
                webView.stopLoading()
                window.close()
            }

            webView.loadHTMLString(html, baseURL: URL(string: "http://127.0.0.1:8765/")!)
            for _ in 0..<200 {
                if delegate.finished || delegate.error != nil { break }
                try await Task.sleep(nanoseconds: 50_000_000)
            }
            if let error = delegate.error { throw error }
            XCTAssertTrue(delegate.finished, "Remote web client failed to load within 10s (sidebar=\(sidebar))")

            _ = try await webView.evaluateJavaScript("""
            (() => {
              window.__thinkCheck = (cond, msg) => { if (!cond) throw new Error(msg); };
              const running = {
                id: "working", title: "Active project", isStreaming: true, status: "Thinking…", queuedCount: 1,
                messages: [
                  { id: "p1", role: "user", text: "Hi" },
                  { id: "r1", role: "assistant", text: "", thinking: "", activities: [] }
                ]
              };
              const priv = { id: "priv", title: "Private Local", isLocalPrivate: true, isStreaming: true, status: "Thinking…", queuedCount: 0, messages: [] };
              const ready = { id: "ready", title: "Idle tab", isStreaming: false, queuedCount: 0, messages: [] };
              window.__thinkFixtures = { running, priv, ready };
              selected = running.id;
              connection(true);
              renderSessions([running, priv, ready]);
              render(running);
              return "rendered";
            })();
            """)
            try await Task.sleep(for: .milliseconds(60))

            _ = try await webView.evaluateJavaScript("""
            (() => {
              const check = window.__thinkCheck;
              const { running, priv, ready } = window.__thinkFixtures;
              const canvasAlpha = (c, x, y) => c.getContext("2d").getImageData(x, y, 1, 1).data[3];
              const hasVisible = c => {
                const d = c.getContext("2d").getImageData(0, 0, c.width, c.height).data;
                for (let i = 3; i < d.length; i += 4) if (d[i] > 24) return true;
                return false;
              };
              check(!document.querySelector(".brain-indicator"), "No legacy brain indicator SVG may remain");
              if (!sidebarLayout) {
                const m = $("messages").querySelector(".run-status .mascot-thinking-indicator");
                check(m && m.tagName === "CANVAS" && m.getAttribute("aria-hidden") === "true", "Browser shows decorative thinking mascot canvas");
                check(canvasAlpha(m, 0, 0) === 0 && canvasAlpha(m, m.width - 1, m.height - 1) === 0 && hasVisible(m), "Browser thinking mascot has transparent corners and visible pixels");
              } else {
                const nav = $("sessions"), progress = $("sessionProgress");
                const button = nav.children[0].children[0], mascot = button.querySelector(".mascot-thinking-indicator");
                const pinned = progress.querySelector(".mascot-thinking-indicator");
                check(mascot && mascot.tagName === "CANVAS" && mascot.getAttribute("aria-hidden") === "true", "Sidebar thinking mascot is a decorative canvas");
                check(canvasAlpha(mascot, 0, 0) === 0 && canvasAlpha(mascot, mascot.width - 1, mascot.height - 1) === 0 && hasVisible(mascot), "Sidebar mascot has transparent corners and visible artwork");
                check(getComputedStyle(pinned).visibility === "visible" && canvasAlpha(pinned, 0, 0) === 0 && hasVisible(pinned), "Pinned progress mascot is visible and transparent");
                const reduced = matchMedia("(prefers-reduced-motion: reduce)").matches;
                check(getComputedStyle(mascot).animationName === (reduced ? "none" : "cantrip-think-bob"), "Active mascot animates unless Reduce Motion is set");
                for (let i = 0; i < 5; i++) { renderSessions([{ ...running }, { ...priv }, { ...ready }]); render({ ...running }); }
                check(mascot === nav.children[0].children[0].querySelector(".mascot-thinking-indicator"), "Polling preserves thinking mascot DOM node");
                connection(false);
                check(getComputedStyle(mascot).animationName === "none" && getComputedStyle(pinned).animationName === "none", "Disconnect pauses mascot animation");
                connection(true);
                hostMascotActivePack = {
                  id: "custom-crimson", builtIn: false, kind: "vector",
                  palette: { bgTop: "#000000", bgBottom: "#000000", primary: "#FF0000", secondary: "#FF0000", accent: "#FF0000", eye: "#FF0000", cheek: "#FF0000", ink: "#FF0000" },
                  vectorSpec: { archetype: "spiritFox", earStyle: "tallFox", eyeStyle: "luminous", tailStyle: "waveFox", markStyle: "diamondRune", accessory: "none" }
                };
                selected = priv.id; renderSessions([running, priv, ready]); render(priv); repaintThinkingMascots();
                const normalC = nav.children[0].children[0].querySelector(".mascot-thinking-indicator");
                const privC = nav.children[1].children[0].querySelector(".mascot-thinking-indicator");
                const normalPx = Array.from(normalC.getContext("2d").getImageData(0, 0, normalC.width, normalC.height).data);
                const privPx = Array.from(privC.getContext("2d").getImageData(0, 0, privC.width, privC.height).data);
                check(privC.dataset.localPrivate === "true" && pinned.dataset.localPrivate === "true", "Private Local marks thinking mascot isolated");
                check(normalPx.join(",") !== privPx.join(","), "Custom host mascot must not leak into Private Local");
                const done = { ...running, isStreaming: false, status: null, queuedCount: 0 };
                selected = done.id; renderSessions([done, ready]); render(done);
                check(getComputedStyle(mascot).visibility === "hidden" && getComputedStyle(mascot).animationName === "none", "Finished work hides and stops mascot animation");
              }
              return "ok";
            })();
            """)
        }
    }
}
