import Foundation
import RealityKit
import simd

/// Procedural geometry for the island. Primitives follow three.js conventions (Y up, cylinders
/// along Y and centred, tori in the XY plane) so the approved mockups port number-for-number.
/// Parts are merged per material by `IslandMeshBuilder`, so one villager limb or one building is
/// a single entity with a handful of draw calls instead of dozens of tiny meshes.
struct IslandGeo {
    var positions: [SIMD3<Float>] = []
    var normals: [SIMD3<Float>] = []
    var uvs: [SIMD2<Float>] = []
    var indices: [UInt32] = []

    mutating func append(_ other: IslandGeo, transform: simd_float4x4 = matrix_identity_float4x4) {
        let base = UInt32(positions.count)
        let normalMatrix = simd_float3x3(
            SIMD3(transform.columns.0.x, transform.columns.0.y, transform.columns.0.z),
            SIMD3(transform.columns.1.x, transform.columns.1.y, transform.columns.1.z),
            SIMD3(transform.columns.2.x, transform.columns.2.y, transform.columns.2.z)
        ).inverse.transpose
        positions.reserveCapacity(positions.count + other.positions.count)
        for p in other.positions {
            let v = transform * SIMD4(p, 1)
            positions.append(SIMD3(v.x, v.y, v.z))
        }
        for n in other.normals { normals.append(simd_normalize(normalMatrix * n)) }
        uvs.append(contentsOf: other.uvs)
        // A mirrored transform flips winding; keep faces pointing out.
        let flips = simd_determinant(normalMatrix) < 0
        var i = 0
        while i + 2 < other.indices.count {
            let a = other.indices[i] + base, b = other.indices[i + 1] + base, c = other.indices[i + 2] + base
            if flips { indices.append(contentsOf: [a, c, b]) } else { indices.append(contentsOf: [a, b, c]) }
            i += 3
        }
    }

    /// Displace vertices along their normals (blobby bushes, rocks and canopies).
    func displaced(_ amount: (SIMD3<Float>) -> Float) -> IslandGeo {
        var out = self
        for i in out.positions.indices {
            out.positions[i] += out.normals[i] * amount(out.positions[i])
        }
        out.recomputeNormals()
        return out
    }

    mutating func recomputeNormals() {
        var acc = [SIMD3<Float>](repeating: .zero, count: positions.count)
        var i = 0
        while i + 2 < indices.count {
            let a = Int(indices[i]), b = Int(indices[i + 1]), c = Int(indices[i + 2])
            let n = simd_cross(positions[b] - positions[a], positions[c] - positions[a])
            acc[a] += n; acc[b] += n; acc[c] += n
            i += 3
        }
        // Weld normals across seams that share a position (lathe/sphere UV seams).
        var byPosition: [SIMD3<Int32>: SIMD3<Float>] = [:]
        func key(_ p: SIMD3<Float>) -> SIMD3<Int32> { SIMD3(Int32((p.x * 2000).rounded()), Int32((p.y * 2000).rounded()), Int32((p.z * 2000).rounded())) }
        for (idx, p) in positions.enumerated() { byPosition[key(p), default: .zero] += acc[idx] }
        normals = positions.map { p in
            let n = byPosition[key(p)] ?? SIMD3(0, 1, 0)
            return simd_length(n) > 1e-8 ? simd_normalize(n) : SIMD3(0, 1, 0)
        }
    }
}

enum IslandShapes {
    static let pi = Float.pi

    static func sphere(_ radius: Float = 1, _ wSeg: Int = 24, _ hSeg: Int = 16,
                       phiStart: Float = 0, phiLength: Float = 2 * .pi,
                       thetaStart: Float = 0, thetaLength: Float = .pi) -> IslandGeo {
        var g = IslandGeo()
        for y in 0...hSeg {
            let v = Float(y) / Float(hSeg)
            for x in 0...wSeg {
                let u = Float(x) / Float(wSeg)
                let phi = phiStart + u * phiLength, theta = thetaStart + v * thetaLength
                let n = SIMD3(-cos(phi) * sin(theta), cos(theta), sin(phi) * sin(theta))
                g.positions.append(n * radius)
                g.normals.append(n)
                g.uvs.append(SIMD2(u, 1 - v))
            }
        }
        let row = UInt32(wSeg + 1)
        for y in 0..<UInt32(hSeg) {
            for x in 0..<UInt32(wSeg) {
                let a = y * row + x + 1, b = y * row + x, c = (y + 1) * row + x, d = (y + 1) * row + x + 1
                if y != 0 || thetaStart > 0 { g.indices.append(contentsOf: [a, b, d]) }
                if y != UInt32(hSeg) - 1 || thetaStart + thetaLength < pi { g.indices.append(contentsOf: [b, c, d]) }
            }
        }
        return g
    }

    /// Surface of revolution around Y. `points` are (radius, y) pairs from bottom to top.
    static func lathe(_ points: [SIMD2<Float>], _ segments: Int = 32,
                      phiStart: Float = 0, phiLength: Float = 2 * .pi) -> IslandGeo {
        var g = IslandGeo()
        for i in 0...segments {
            let phi = phiStart + Float(i) / Float(segments) * phiLength
            let s = sin(phi), c = cos(phi)
            for (j, p) in points.enumerated() {
                g.positions.append(SIMD3(p.x * s, p.y, p.x * c))
                g.uvs.append(SIMD2(Float(i) / Float(segments), Float(j) / Float(max(1, points.count - 1))))
            }
        }
        let n = UInt32(points.count)
        for i in 0..<UInt32(segments) {
            for j in 0..<(n - 1) {
                let a = i * n + j, b = a + n, c = a + n + 1, d = a + 1
                g.indices.append(contentsOf: [a, b, d, b, c, d])
            }
        }
        g.normals = Array(repeating: SIMD3(0, 1, 0), count: g.positions.count)
        g.recomputeNormals()
        return g
    }

    static func cylinder(_ rTop: Float, _ rBottom: Float, _ height: Float, _ radial: Int = 24,
                         openEnded: Bool = false, thetaStart: Float = 0, thetaLength: Float = 2 * .pi) -> IslandGeo {
        var g = IslandGeo()
        let half = height / 2
        let slope = (rBottom - rTop) / max(height, 1e-5)
        for y in 0...1 {
            let v = Float(y)
            let r = v * (rBottom - rTop) + rTop
            for x in 0...radial {
                let u = Float(x) / Float(radial)
                let theta = u * thetaLength + thetaStart
                let s = sin(theta), c = cos(theta)
                g.positions.append(SIMD3(r * s, -v * height + half, r * c))
                g.normals.append(simd_normalize(SIMD3(s, slope, c)))
                g.uvs.append(SIMD2(u, 1 - v))
            }
        }
        let row = UInt32(radial + 1)
        for x in 0..<UInt32(radial) {
            let a = x, b = row + x, c = row + x + 1, d = x + 1
            g.indices.append(contentsOf: [a, b, d, b, c, d])
        }
        if !openEnded {
            if rTop > 0 { g.append(disc(rTop, radial, thetaStart: thetaStart, thetaLength: thetaLength), transform: translation(0, half, 0)) }
            if rBottom > 0 { g.append(disc(rBottom, radial, thetaStart: thetaStart, thetaLength: thetaLength), transform: translation(0, -half, 0) * rotationX(.pi)) }
        }
        return g
    }

    static func cone(_ radius: Float, _ height: Float, _ radial: Int = 16, openEnded: Bool = false) -> IslandGeo {
        cylinder(0, radius, height, radial, openEnded: openEnded)
    }

    /// Horizontal disc facing +Y.
    static func disc(_ radius: Float, _ segments: Int = 24, thetaStart: Float = 0, thetaLength: Float = 2 * .pi) -> IslandGeo {
        var g = IslandGeo()
        g.positions.append(.zero); g.normals.append(SIMD3(0, 1, 0)); g.uvs.append(SIMD2(0.5, 0.5))
        for i in 0...segments {
            let t = thetaStart + Float(i) / Float(segments) * thetaLength
            g.positions.append(SIMD3(radius * sin(t), 0, radius * cos(t)))
            g.normals.append(SIMD3(0, 1, 0))
            g.uvs.append(SIMD2(0.5 + sin(t) * 0.5, 0.5 + cos(t) * 0.5))
        }
        for i in 1...UInt32(segments) { g.indices.append(contentsOf: [0, i, i + 1]) }
        return g
    }

    /// Torus in the XY plane around Z, like three.js `TorusGeometry`.
    static func torus(_ radius: Float, _ tube: Float, _ radialSeg: Int = 10, _ tubularSeg: Int = 32, arc: Float = 2 * .pi) -> IslandGeo {
        var g = IslandGeo()
        for j in 0...radialSeg {
            for i in 0...tubularSeg {
                let u = Float(i) / Float(tubularSeg) * arc
                let v = Float(j) / Float(radialSeg) * 2 * .pi
                let center = SIMD3(radius * cos(u), radius * sin(u), 0)
                let p = SIMD3((radius + tube * cos(v)) * cos(u), (radius + tube * cos(v)) * sin(u), tube * sin(v))
                g.positions.append(p)
                g.normals.append(simd_normalize(p - center))
                g.uvs.append(SIMD2(Float(i) / Float(tubularSeg), Float(j) / Float(radialSeg)))
            }
        }
        let row = UInt32(tubularSeg + 1)
        for j in 1...UInt32(radialSeg) {
            for i in 1...UInt32(tubularSeg) {
                let a = row * j + i - 1, b = row * (j - 1) + i - 1, c = row * (j - 1) + i, d = row * j + i
                g.indices.append(contentsOf: [a, b, d, b, c, d])
            }
        }
        return g
    }

    static func capsule(_ radius: Float, _ length: Float, _ radial: Int = 14, _ capSeg: Int = 6) -> IslandGeo {
        var pts: [SIMD2<Float>] = []
        for i in 0...capSeg {
            let a = -Float.pi / 2 + Float(i) / Float(capSeg) * (Float.pi / 2)
            pts.append(SIMD2(cos(a) * radius, -length / 2 + sin(a) * radius))
        }
        for i in 0...capSeg {
            let a = Float(i) / Float(capSeg) * (Float.pi / 2)
            pts.append(SIMD2(cos(a) * radius, length / 2 + sin(a) * radius))
        }
        pts[0].x = 0; pts[pts.count - 1].x = 0
        return lathe(pts, radial)
    }

    static func box(_ w: Float, _ h: Float, _ d: Float) -> IslandGeo {
        var g = IslandGeo()
        let hx = w / 2, hy = h / 2, hz = d / 2
        let faces: [(SIMD3<Float>, SIMD3<Float>, SIMD3<Float>)] = [
            (SIMD3(1, 0, 0), SIMD3(0, 0, -1), SIMD3(0, 1, 0)), (SIMD3(-1, 0, 0), SIMD3(0, 0, 1), SIMD3(0, 1, 0)),
            (SIMD3(0, 1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, -1)), (SIMD3(0, -1, 0), SIMD3(1, 0, 0), SIMD3(0, 0, 1)),
            (SIMD3(0, 0, 1), SIMD3(1, 0, 0), SIMD3(0, 1, 0)), (SIMD3(0, 0, -1), SIMD3(-1, 0, 0), SIMD3(0, 1, 0)),
        ]
        let half = SIMD3(hx, hy, hz)
        for (n, u, v) in faces {
            let base = UInt32(g.positions.count)
            let du = abs(simd_dot(u, half)), dv = abs(simd_dot(v, half)), dn = abs(simd_dot(n, half))
            for (su, sv) in [(-1, -1), (1, -1), (1, 1), (-1, 1)] as [(Float, Float)] {
                g.positions.append(n * dn + u * du * su + v * dv * sv)
                g.normals.append(n)
                g.uvs.append(SIMD2((su + 1) / 2, (sv + 1) / 2))
            }
            g.indices.append(contentsOf: [base, base + 1, base + 2, base, base + 2, base + 3])
        }
        return g
    }

    /// Rounded box: a sphere of radius `r` split along each axis and pushed out to the box faces.
    static func roundedBox(_ w: Float, _ h: Float, _ d: Float, _ r: Float = 0.06, _ seg: Int = 3) -> IslandGeo {
        let rr = min(r, min(w, min(h, d)) / 2 - 0.0005)
        guard rr > 0.002 else { return box(w, h, d) }
        let wSeg = seg * 4 + 1, hSeg = seg * 2 + 1
        var g = sphere(rr, wSeg, hSeg)
        let inner = SIMD3(max(0, w / 2 - rr), max(0, h / 2 - rr), max(0, d / 2 - rr))
        for i in g.positions.indices {
            let p = g.positions[i]
            g.positions[i] = p + SIMD3(p.x >= 0 ? inner.x : -inner.x, p.y >= 0 ? inner.y : -inner.y, p.z >= 0 ? inner.z : -inner.z)
        }
        return g
    }

    static func octahedron(_ r: Float) -> IslandGeo {
        var g = IslandGeo()
        let v: [SIMD3<Float>] = [SIMD3(1, 0, 0), SIMD3(-1, 0, 0), SIMD3(0, 1, 0), SIMD3(0, -1, 0), SIMD3(0, 0, 1), SIMD3(0, 0, -1)]
        let faces: [(Int, Int, Int)] = [(0, 2, 4), (0, 4, 3), (0, 3, 5), (0, 5, 2), (1, 2, 5), (1, 5, 3), (1, 3, 4), (1, 4, 2)]
        for (a, b, c) in faces {
            let n = simd_normalize(v[a] + v[b] + v[c])
            let base = UInt32(g.positions.count)
            for k in [a, b, c] { g.positions.append(v[k] * r); g.normals.append(n); g.uvs.append(.zero) }
            g.indices.append(contentsOf: [base, base + 1, base + 2])
        }
        return g
    }

    /// Tube following a Catmull-Rom curve through `points`.
    static func tube(_ points: [SIMD3<Float>], radius: Float, segments: Int = 24, radial: Int = 8) -> IslandGeo {
        func cr(_ t: Float) -> SIMD3<Float> {
            let n = points.count - 1
            let f = t * Float(n), i = min(n - 1, Int(f)), u = f - Float(i)
            let p0 = points[max(0, i - 1)], p1 = points[i], p2 = points[i + 1], p3 = points[min(n, i + 2)]
            let u2 = u * u, u3 = u2 * u
            return 0.5 * ((2 * p1) + (-p0 + p2) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u2 + (-p0 + 3 * p1 - 3 * p2 + p3) * u3)
        }
        var g = IslandGeo()
        var prevNormal = SIMD3<Float>(1, 0, 0)
        for s in 0...segments {
            let t = Float(s) / Float(segments)
            let p = cr(t)
            let tangent = simd_normalize(cr(min(1, t + 0.01)) - cr(max(0, t - 0.01)))
            var normal = simd_normalize(simd_cross(tangent, simd_cross(prevNormal, tangent)))
            if !normal.x.isFinite { normal = SIMD3(1, 0, 0) }
            prevNormal = normal
            let binormal = simd_cross(tangent, normal)
            for k in 0...radial {
                let a = Float(k) / Float(radial) * 2 * .pi
                let n = normal * cos(a) + binormal * sin(a)
                g.positions.append(p + n * radius); g.normals.append(n); g.uvs.append(SIMD2(t, Float(k) / Float(radial)))
            }
        }
        let row = UInt32(radial + 1)
        for s in 0..<UInt32(segments) {
            for k in 0..<UInt32(radial) {
                let a = s * row + k, b = (s + 1) * row + k, c = (s + 1) * row + k + 1, d = s * row + k + 1
                g.indices.append(contentsOf: [a, b, d, b, c, d])
            }
        }
        return g
    }

    /// Triangular prism for cottage gables; triangle in XY (base on y=0), extruded along Z.
    static func gable(width: Float, pitch: Float, depth: Float) -> IslandGeo {
        var g = IslandGeo()
        let l = SIMD3<Float>(-width / 2, 0, 0), r = SIMD3<Float>(width / 2, 0, 0), t = SIMD3<Float>(0, pitch, 0)
        let front = SIMD3<Float>(0, 0, depth / 2), back = SIMD3<Float>(0, 0, -depth / 2)
        func tri(_ a: SIMD3<Float>, _ b: SIMD3<Float>, _ c: SIMD3<Float>) {
            let n = simd_normalize(simd_cross(b - a, c - a))
            let base = UInt32(g.positions.count)
            for p in [a, b, c] { g.positions.append(p); g.normals.append(n); g.uvs.append(SIMD2(p.x, p.y)) }
            g.indices.append(contentsOf: [base, base + 1, base + 2])
        }
        tri(l + front, r + front, t + front)
        tri(r + back, l + back, t + back)
        return g
    }

    /// Lumpy sphere used for bushes, rocks and leaf lobes (`blob` in the mockup).
    static func blob(_ r: Float, seed: Float, _ wSeg: Int = 14, _ hSeg: Int = 10) -> IslandGeo {
        sphere(r, wSeg, hSeg).displaced { p in
            let n = sin(p.x * 9.1 + seed * 1.7) * cos(p.z * 8.3 + seed) + sin(p.y * 7.7 + seed * 0.3)
            return n * r * 0.06
        }
    }

    // MARK: transforms

    static func translation(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 {
        var m = matrix_identity_float4x4
        m.columns.3 = SIMD4(x, y, z, 1)
        return m
    }
    static func scale(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 { simd_float4x4(diagonal: SIMD4(x, y, z, 1)) }
    static func rotationX(_ a: Float) -> simd_float4x4 { simd_float4x4(simd_quatf(angle: a, axis: SIMD3(1, 0, 0))) }
    static func rotationY(_ a: Float) -> simd_float4x4 { simd_float4x4(simd_quatf(angle: a, axis: SIMD3(0, 1, 0))) }
    static func rotationZ(_ a: Float) -> simd_float4x4 { simd_float4x4(simd_quatf(angle: a, axis: SIMD3(0, 0, 1))) }
    /// Rotate +Y onto `dir` (three.js `quaternion.setFromUnitVectors(up, dir)`).
    static func orient(_ dir: SIMD3<Float>) -> simd_float4x4 {
        simd_float4x4(simd_quatf(from: SIMD3(0, 1, 0), to: simd_normalize(dir)))
    }
    /// three.js default Euler order XYZ.
    static func euler(_ x: Float, _ y: Float, _ z: Float) -> simd_float4x4 { rotationX(x) * rotationY(y) * rotationZ(z) }
}

/// Collects geometry per material and emits one `ModelEntity`.
@MainActor
final class IslandMeshBuilder {
    private var parts: [IslandMaterialKey: IslandGeo] = [:]
    private var order: [IslandMaterialKey] = []

    var isEmpty: Bool { parts.isEmpty }

    func add(_ geo: IslandGeo, _ material: IslandMaterialKey, _ transform: simd_float4x4 = matrix_identity_float4x4) {
        if parts[material] == nil { order.append(material) }
        parts[material, default: IslandGeo()].append(geo, transform: transform)
    }

    /// Convenience: `M(geo, mat, x, y, z)` with an optional local rotation/scale applied first.
    func add(_ geo: IslandGeo, _ material: IslandMaterialKey, at p: SIMD3<Float>,
             rotation: simd_float4x4 = matrix_identity_float4x4, scale s: SIMD3<Float> = SIMD3(1, 1, 1),
             parent: simd_float4x4 = matrix_identity_float4x4) {
        let t = parent * IslandShapes.translation(p.x, p.y, p.z) * rotation * IslandShapes.scale(s.x, s.y, s.z)
        add(geo, material, t)
    }

    func build(name: String = "island") -> ModelEntity? {
        guard !parts.isEmpty else { return nil }
        var descriptors: [MeshDescriptor] = []
        var materials: [any RealityKit.Material] = []
        for (index, key) in order.enumerated() {
            guard let geo = parts[key], !geo.indices.isEmpty else { continue }
            var d = MeshDescriptor(name: "\(name)-\(index)")
            d.positions = MeshBuffers.Positions(geo.positions)
            d.normals = MeshBuffers.Normals(geo.normals)
            d.textureCoordinates = MeshBuffers.TextureCoordinates(geo.uvs)
            d.primitives = .triangles(geo.indices)
            d.materials = .allFaces(UInt32(materials.count))
            descriptors.append(d)
            materials.append(IslandMaterials.material(key))
        }
        guard !descriptors.isEmpty, let mesh = try? MeshResource.generate(from: descriptors) else { return nil }
        let entity = ModelEntity(mesh: mesh, materials: materials)
        entity.name = name
        return entity
    }
}
