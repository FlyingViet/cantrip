import CoreGraphics
import Foundation
import RealityKit
import UIKit

/// Material identity used to merge geometry: same key → same draw call.
struct IslandMaterialKey: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        /// Matte painted wood/plaster/leaves.
        case toon
        /// Fleece, fur and knit: matte with a soft sheen so characters read as plush toys.
        case plush
        /// Eyes, noses, water.
        case glossy
        /// Flat colour that ignores light (eye highlights, LED bulbs, signs at night).
        case unlit
        /// Lit-from-inside glow (windows, lamps, lighthouse) — emissive on top of the base.
        case glow
        /// Unlit with alpha (foam, cheek blush, light beams).
        case translucent(Float)
        /// Base-colour texture generated in code (`IslandTextures`).
        case textured(String)
        /// Unlit generated texture (sky dome, signs).
        case unlitTextured(String)
    }

    var kind: Kind
    var color: UInt32

    static func toon(_ c: UInt32) -> Self { .init(kind: .toon, color: c) }
    static func plush(_ c: UInt32) -> Self { .init(kind: .plush, color: c) }
    static func glossy(_ c: UInt32) -> Self { .init(kind: .glossy, color: c) }
    static func unlit(_ c: UInt32) -> Self { .init(kind: .unlit, color: c) }
    static func glow(_ c: UInt32) -> Self { .init(kind: .glow, color: c) }
    static func clear(_ c: UInt32, _ opacity: Float) -> Self { .init(kind: .translucent(opacity), color: c) }
    static func texture(_ name: String, tint: UInt32 = 0xFFFFFF) -> Self { .init(kind: .textured(name), color: tint) }
    static func unlitTexture(_ name: String) -> Self { .init(kind: .unlitTextured(name), color: 0xFFFFFF) }
}

extension UIColor {
    convenience init(islandHex hex: UInt32, alpha: CGFloat = 1) {
        self.init(red: CGFloat((hex >> 16) & 0xFF) / 255, green: CGFloat((hex >> 8) & 0xFF) / 255,
                  blue: CGFloat(hex & 0xFF) / 255, alpha: alpha)
    }
}

enum IslandColor {
    static func rgb(_ hex: UInt32) -> SIMD3<Float> {
        SIMD3(Float((hex >> 16) & 0xFF) / 255, Float((hex >> 8) & 0xFF) / 255, Float(hex & 0xFF) / 255)
    }
    static func hex(_ c: SIMD3<Float>) -> UInt32 {
        let q = simd_clamp(c, SIMD3(repeating: 0), SIMD3(repeating: 1)) * 255
        return (UInt32(q.x.rounded()) << 16) | (UInt32(q.y.rounded()) << 8) | UInt32(q.z.rounded())
    }
    static func scaled(_ hex: UInt32, _ k: Float) -> UInt32 { Self.hex(rgb(hex) * k) }
    static func mix(_ a: UInt32, _ b: UInt32, _ t: Float) -> UInt32 { hex(rgb(a) + (rgb(b) - rgb(a)) * t) }
}

@MainActor
enum IslandMaterials {
    private static var cache: [IslandMaterialKey: any RealityKit.Material] = [:]

    static func material(_ key: IslandMaterialKey) -> any RealityKit.Material {
        if let hit = cache[key] { return hit }
        let made = make(key)
        cache[key] = made
        return made
    }

    /// Drop cached materials (memory warning / island torn down).
    static func purge() {
        cache.removeAll()
        IslandTextures.purge()
    }

    private static func make(_ key: IslandMaterialKey) -> any RealityKit.Material {
        let color = UIColor(islandHex: key.color)
        switch key.kind {
        case .toon:
            var m = PhysicallyBasedMaterial()
            m.baseColor = .init(tint: color)
            m.roughness = 0.92
            m.metallic = 0.0
            m.specular = 0.18
            return m
        case .plush:
            var m = PhysicallyBasedMaterial()
            m.baseColor = .init(tint: color)
            m.roughness = 1.0
            m.metallic = 0.0
            m.specular = 0.1
            m.sheen = .init(tint: color.withAlphaComponent(0.25))
            return m
        case .glossy:
            var m = PhysicallyBasedMaterial()
            m.baseColor = .init(tint: color)
            m.roughness = 0.18
            m.metallic = 0.0
            m.specular = 0.6
            return m
        case .unlit:
            // Unlit things (bulbs, clouds, stars) keep their exact colour: no tone-map dimming.
            var m = UnlitMaterial(applyPostProcessToneMap: false)
            m.color = .init(tint: color)
            return m
        case .glow:
            var m = PhysicallyBasedMaterial()
            m.baseColor = .init(tint: color)
            m.emissiveColor = .init(color: color)
            m.emissiveIntensity = 1.6
            m.roughness = 0.6
            return m
        case .translucent(let opacity):
            var m = UnlitMaterial(color: color)
            m.blending = .transparent(opacity: .init(floatLiteral: opacity))
            return m
        case .textured(let name):
            var m = PhysicallyBasedMaterial()
            if let tex = IslandTextures.texture(name) {
                m.baseColor = .init(tint: color, texture: .init(tex))
            } else {
                m.baseColor = .init(tint: color)
            }
            m.roughness = name == "sea" ? 0.3 : 0.95
            m.specular = name == "sea" ? 0.5 : 0.15
            m.metallic = 0.0
            return m
        case .unlitTextured(let name):
            var m = UnlitMaterial(applyPostProcessToneMap: false)
            if let tex = IslandTextures.texture(name) {
                m.color = .init(tint: .white, texture: .init(tex))
            }
            return m
        }
    }
}

/// Small textures drawn in code, registered by name before the materials that use them.
@MainActor
enum IslandTextures {
    private static var made: [String: TextureResource] = [:]
    private static var makers: [String: () -> CGImage?] = [:]

    static func register(_ name: String, _ maker: @escaping () -> CGImage?) {
        makers[name] = maker
    }

    /// Replace a texture in place (sky colours change with the sun).
    static func update(_ name: String, image: CGImage) {
        if let tex = made[name] {
            try? tex.replace(withImage: image, options: .init(semantic: .color))
        } else {
            made[name] = try? TextureResource(image: image, options: .init(semantic: .color))
        }
    }

    static func texture(_ name: String) -> TextureResource? {
        if let hit = made[name] { return hit }
        guard let image = makers[name]?() else { return nil }
        let tex = try? TextureResource(image: image, options: .init(semantic: .color))
        made[name] = tex
        return tex
    }

    static func purge() { made.removeAll() }

    /// RGBA8 bitmap drawn by `draw(x, y) -> 0xRRGGBB`.
    static func image(width: Int, height: Int, _ pixel: (Int, Int) -> UInt32) -> CGImage? {
        var data = [UInt8](repeating: 255, count: width * height * 4)
        for y in 0..<height {
            for x in 0..<width {
                let c = pixel(x, y), i = (y * width + x) * 4
                data[i] = UInt8((c >> 16) & 0xFF); data[i + 1] = UInt8((c >> 8) & 0xFF); data[i + 2] = UInt8(c & 0xFF)
            }
        }
        guard let provider = CGDataProvider(data: Data(data) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32, bytesPerRow: width * 4,
                       space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }

    /// Draw with Core Graphics (signs, plaza tiles).
    static func drawn(width: Int, height: Int, _ draw: (CGContext) -> Void) -> CGImage? {
        guard let ctx = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                                  space: CGColorSpace(name: CGColorSpace.sRGB)!, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue) else { return nil }
        ctx.translateBy(x: 0, y: CGFloat(height))
        ctx.scaleBy(x: 1, y: -1)
        draw(ctx)
        return ctx.makeImage()
    }
}
