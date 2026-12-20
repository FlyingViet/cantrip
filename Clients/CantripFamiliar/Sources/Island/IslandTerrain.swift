import Foundation
import simd

/// Height field and shoreline of the island (port of island.js `H` / `edgeR`). Deterministic,
/// so the walkers, grass and props all agree on where the ground is.
enum IslandTerrain {
    static func hash(_ x: Float, _ z: Float) -> Float {
        let s = sin(x * 127.1 + z * 311.7) * 43758.5453
        return s - floor(s)
    }

    static func vnoise(_ x: Float, _ z: Float) -> Float {
        let xi = floor(x), zi = floor(z), xf = x - xi, zf = z - zi
        let u = xf * xf * (3 - 2 * xf), v = zf * zf * (3 - 2 * zf)
        let a = hash(xi, zi), b = hash(xi + 1, zi), c = hash(xi, zi + 1), d = hash(xi + 1, zi + 1)
        return a + (b - a) * u + (c - a) * v + (a - b - c + d) * u * v
    }

    static func fbm(_ x: Float, _ z: Float) -> Float {
        vnoise(x, z) * 0.5 + vnoise(x * 2.1, z * 2.1) * 0.27 + vnoise(x * 4.3, z * 4.3) * 0.15 - 0.46
    }

    static func smooth(_ a: Float, _ b: Float, _ t: Float) -> Float {
        let k = min(1, max(0, (t - a) / (b - a)))
        return k * k * (3 - 2 * k)
    }

    /// Shoreline radius in a direction.
    static func edgeR(_ x: Float, _ z: Float) -> Float {
        let a = atan2(z, x)
        return 17.5 + 2.6 * sin(a * 3 + 0.5) + 1.6 * sin(a * 5 + 1.7) + 2.5 * fbm(x * 0.09, z * 0.09)
    }

    static func height(_ x: Float, _ z: Float) -> Float {
        let r = (x * x + z * z).squareRoot(), e = edgeR(x, z)
        let plateau = 1.0 + 0.35 * fbm(x * 0.13 + 3, z * 0.13)
        let t = smooth(e - 6.5, e + 0.5, r)
        let beach = 0.25 - (r - e) * 0.12
        var h = plateau * (1 - t) + beach * t
        h -= smooth(e, e + 5, r) * 2.2
        return max(h, -2.6)
    }

    static func grassAmount(_ x: Float, _ z: Float, _ h: Float) -> Float {
        smooth(0.55, 0.85, h + 0.25 * fbm(x * 0.5, z * 0.5))
    }

    /// The shoreline point in a direction, refined a few times (edgeR depends on position).
    static func shore(angle a: Float, offset: Float = 0) -> SIMD2<Float> {
        let cx = cos(a), cz = sin(a)
        var e = edgeR(cx, cz)
        for _ in 0..<4 { e = edgeR(cx * e, cz * e) }
        return SIMD2(cx * (e + offset), cz * (e + offset))
    }
}

/// A trail painted into the ground texture from the plaza toward a place.
struct IslandTrail: Equatable, Sendable {
    var from: SIMD2<Float>
    var to: SIMD2<Float>

    /// Gentle S-curve like the mockup's `stones()` path.
    func point(_ t: Float) -> SIMD2<Float> {
        let d = to - from, l = max(simd_length(d), 0.001)
        let bend = sin(t * .pi) * 0.5
        return from + d * t + SIMD2(d.y / l * bend, -d.x / l * bend)
    }
}
