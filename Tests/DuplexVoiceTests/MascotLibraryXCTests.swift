import CryptoKit
import Foundation
import ImageIO
import UniformTypeIdentifiers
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

        // 1. Paired client generates a new dynamic mascot and renames mascot on host
        let (genCode, genBody) = try await pairedRequest("POST", "/api/v1/mascots/generate", body: [
            "prompt": "ember fox spirit with glowing crown",
            "title": "Ember Kit",
            "activate": true,
        ])
        XCTAssertEqual(genCode, 200)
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
}
