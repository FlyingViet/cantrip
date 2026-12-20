import CoreGraphics
import Foundation
import Metal
import RealityKit
import simd

/// Where walkers pressed the grass down recently. Pure bookkeeping (unit-tested): the island feeds
/// it walker positions each drawn frame, and the newest points become the push field the GPU bends
/// blades away from. Trail points fade over `life` seconds, so flattened grass springs back.
struct IslandGrassTrail: Equatable {
    struct Point: Equatable {
        var id: String
        var position: SIMD2<Float>
        var age: Float
    }

    struct Actor: Equatable {
        var id: String
        var position: SIMD2<Float>
        var moving: Bool
    }

    static let life: Float = 2.5
    static let maxPush = 24
    static let spacing: Float = 0.25

    private(set) var points: [Point] = []

    /// Age the trail by `dt` seconds and drop a new point behind anyone who moved `spacing` metres.
    mutating func advance(dt: Float, actors: [Actor]) {
        for i in points.indices { points[i].age += dt }
        points.removeAll { $0.age >= Self.life }
        for a in actors where a.moving {
            let last = points.last { $0.id == a.id }
            if last.map({ simd_distance($0.position, a.position) > Self.spacing }) ?? true {
                points.append(Point(id: a.id, position: a.position, age: 0))
            }
        }
    }

    /// Push points for the GPU: everyone standing on the grass at full strength, then the newest
    /// trail points, fading as they age. At most `maxPush`.
    func pushes(actors: [Actor]) -> [SIMD4<Float>] {
        var out = actors.prefix(Self.maxPush).map { SIMD4($0.position.x, $0.position.y, 1, 0) }
        for p in points.reversed() where out.count < Self.maxPush {
            out.append(SIMD4(p.position.x, p.position.y, 0.85 * pow(1 - p.age / Self.life, 1.6), 0))
        }
        return out
    }

    /// Grass is still springing back (frames are needed until it settles).
    var isSettling: Bool { !points.isEmpty }
}

/// Interactive grass: one merged blade mesh whose positions a Metal compute pass rewrites each
/// drawn frame (wind sway plus the walkers' push field). Nothing runs while the island sleeps:
/// the last bent pose simply stays on screen.
@MainActor
final class IslandGrass {
    private struct Blade {
        var base: SIMD4<Float>    // x, y, z, yaw
        var shape: SIMD4<Float>   // half width, height, lean x, lean z
        var extra: SIMD4<Float>   // visible scale, 0, 0, 0
    }

    private struct Uniforms {
        var time: Float
        var wind: Float
        var pushCount: UInt32
        var vertexCount: UInt32
    }

    static let vertsPerBlade = 6
    /// Map of cleared ground (plaza, paths, buildings, props) over the island's extent.
    static let maskSize = 256
    static let maskSpan: Float = 44

    let entity: ModelEntity
    let bladeCount: Int
    private let mesh: LowLevelMesh
    private let queue: MTLCommandQueue
    private let pipeline: MTLComputePipelineState
    private let blades: MTLBuffer
    private(set) var trail = IslandGrassTrail()
    private var lastTime: Float = 0

    /// nil when Metal compute isn't available (the island simply has no blades).
    init?(seed: UInt64 = 7, tufts: Int = 11_000) {
        guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue(),
              let library = device.makeDefaultLibrary(), let fn = library.makeFunction(name: "islandGrassBend"),
              let pipeline = try? device.makeComputePipelineState(function: fn) else { return nil }
        self.queue = queue
        self.pipeline = pipeline

        var list = IslandGrass.scatter(seed: seed, tufts: tufts)
        bladeCount = list.count
        guard bladeCount > 0, let buffer = device.makeBuffer(bytes: &list, length: MemoryLayout<Blade>.stride * bladeCount,
                                                              options: .storageModeShared) else { return nil }
        blades = buffer

        let vertexCount = bladeCount * Self.vertsPerBlade, indexCount = bladeCount * 12
        let descriptor = LowLevelMesh.Descriptor(
            vertexCapacity: vertexCount,
            vertexAttributes: [
                .init(semantic: .position, format: .float3, layoutIndex: 0, offset: 0),
                .init(semantic: .normal, format: .float3, layoutIndex: 1, offset: 0),
                .init(semantic: .uv0, format: .float2, layoutIndex: 1, offset: 12),
            ],
            vertexLayouts: [.init(bufferIndex: 0, bufferStride: 12), .init(bufferIndex: 1, bufferStride: 20)],
            indexCapacity: indexCount, indexType: .uint32)
        guard let mesh = try? LowLevelMesh(descriptor: descriptor) else { return nil }
        self.mesh = mesh
        // Rest pose (the compute pass bends it from the first drawn frame on).
        mesh.withUnsafeMutableBytes(bufferIndex: 0) { raw in
            let out = raw.bindMemory(to: Float.self)
            for (b, blade) in list.enumerated() {
                for k in 0..<Self.vertsPerBlade {
                    let p = IslandGrass.restVertex(blade, k)
                    let i = (b * Self.vertsPerBlade + k) * 3
                    out[i] = p.x; out[i + 1] = p.y; out[i + 2] = p.z
                }
            }
        }
        // Normals point up so blades light like the lawn under them; u picks a tint, v runs root→tip.
        mesh.withUnsafeMutableBytes(bufferIndex: 1) { raw in
            let out = raw.bindMemory(to: Float.self)
            for b in 0..<list.count {
                let column = (Float(b % 16) + 0.5) / 16
                for k in 0..<Self.vertsPerBlade {
                    let i = (b * Self.vertsPerBlade + k) * 5
                    out[i] = 0; out[i + 1] = 1; out[i + 2] = 0
                    out[i + 3] = column; out[i + 4] = Float(k / 2) * 0.5
                }
            }
        }
        mesh.withUnsafeMutableIndices { raw in
            let out = raw.bindMemory(to: UInt32.self)
            let quad: [UInt32] = [0, 1, 2, 1, 3, 2, 2, 3, 4, 3, 5, 4]
            for b in 0..<list.count {
                let base = UInt32(b * Self.vertsPerBlade)
                for (j, q) in quad.enumerated() { out[b * 12 + j] = base + q }
            }
        }
        mesh.parts.replaceAll([LowLevelMesh.Part(indexCount: indexCount, topology: .triangle, materialIndex: 0,
                                                 bounds: BoundingBox(min: SIMD3(-22, -1, -22), max: SIMD3(22, 3, 22)))])
        guard let resource = try? MeshResource(from: mesh) else { return nil }

        IslandGrass.registerTexture()
        var material = PhysicallyBasedMaterial()
        if let tex = IslandTextures.texture("grass-blades") { material.baseColor = .init(tint: .white, texture: .init(tex)) }
        material.roughness = 0.95
        material.specular = 0.1
        material.metallic = 0.0
        material.faceCulling = .none
        entity = ModelEntity(mesh: resource, materials: [material])
        entity.name = "grass"
        entity.components.set(DynamicLightShadowComponent(castsShadow: false))
    }

    // MARK: per frame

    /// Bend the blades for this frame. Called only while the island is drawing.
    func update(time: Float, actors: [IslandGrassTrail.Actor]) {
        let dt = max(0, min(0.5, time - lastTime))
        lastTime = time
        trail.advance(dt: dt, actors: actors)
        var pushes = trail.pushes(actors: actors)
        if pushes.isEmpty { pushes = [.zero] }
        var u = Uniforms(time: time, wind: 1, pushCount: UInt32(pushes.count),
                         vertexCount: UInt32(bladeCount * Self.vertsPerBlade))
        guard let cb = queue.makeCommandBuffer() else { return }
        let positions = mesh.replace(bufferIndex: 0, using: cb)
        guard let enc = cb.makeComputeCommandEncoder() else { return }
        enc.setComputePipelineState(pipeline)
        enc.setBuffer(blades, offset: 0, index: 0)
        enc.setBuffer(positions, offset: 0, index: 1)
        enc.setBytes(&u, length: MemoryLayout<Uniforms>.stride, index: 2)
        enc.setBytes(&pushes, length: MemoryLayout<SIMD4<Float>>.stride * pushes.count, index: 3)
        let width = min(pipeline.maxTotalThreadsPerThreadgroup, 256)
        enc.dispatchThreads(MTLSize(width: Int(u.vertexCount), height: 1, depth: 1),
                            threadsPerThreadgroup: MTLSize(width: width, height: 1, depth: 1))
        enc.endEncoding()
        cb.commit()
    }

    /// Grass is springing back where someone walked: keep drawing until it settles.
    var isSettling: Bool { trail.isSettling }

    // MARK: clearing

    /// Keep blades off the plaza, paths, building lots, props and toys. Cheap enough to redo when
    /// a building or the theme changes (a coarse raster, then one lookup per blade).
    func clear(circles: [(SIMD2<Float>, Float)], trails: [IslandTrail]) {
        let mask = Self.clearMask(circles: circles, trails: trails)
        let n = Self.maskSize, span = Self.maskSpan
        let list = blades.contents().bindMemory(to: Blade.self, capacity: bladeCount)
        for i in 0..<bladeCount {
            let x = list[i].base.x, z = list[i].base.z
            let cx = Int((x / span + 0.5) * Float(n)), cz = Int((z / span + 0.5) * Float(n))
            let cleared = (0..<n).contains(cx) && (0..<n).contains(cz) && mask[cz * n + cx]
            list[i].extra.x = cleared ? 0 : 1
        }
    }

    /// true = no grass in that cell.
    static func clearMask(circles: [(SIMD2<Float>, Float)], trails: [IslandTrail]) -> [Bool] {
        let n = maskSize, span = maskSpan, cell = span / Float(n)
        var mask = [Bool](repeating: false, count: n * n)
        func stamp(_ c: SIMD2<Float>, _ r: Float) {
            let x0 = max(0, Int(((c.x - r) / span + 0.5) * Float(n))), x1 = min(n - 1, Int(((c.x + r) / span + 0.5) * Float(n)))
            let z0 = max(0, Int(((c.y - r) / span + 0.5) * Float(n))), z1 = min(n - 1, Int(((c.y + r) / span + 0.5) * Float(n)))
            guard x0 <= x1, z0 <= z1 else { return }
            for cz in z0...z1 {
                for cx in x0...x1 {
                    let p = SIMD2((Float(cx) + 0.5) * cell - span / 2, (Float(cz) + 0.5) * cell - span / 2)
                    if simd_distance(p, c) <= r { mask[cz * n + cx] = true }
                }
            }
        }
        for (c, r) in circles { stamp(c, r) }
        for t in trails {
            for k in 0...40 { stamp(t.point(Float(k) / 40), 0.42) }
        }
        return mask
    }

    // MARK: layout

    /// Taller meadow patches between the buildings (approved layout).
    static let meadows: [(SIMD2<Float>, Float)] = [(SIMD2(-4.4, 5.4), 2.3), (SIMD2(5.6, -1.0), 1.6), (SIMD2(-1.0, -7.0), 1.8)]

    /// Tufts of 4–6 blades scattered over the lawn (not the sand or the plaza).
    private static func scatter(seed: UInt64, tufts: Int) -> [Blade] {
        var s = seed | 1
        func r() -> Float { s ^= s << 13; s ^= s >> 7; s ^= s << 17; return Float(s % 1_000_000) / 1_000_000 }
        var out: [Blade] = []
        out.reserveCapacity(tufts * 5)
        var tries = 0
        while out.count < tufts * 5, tries < tufts * 12 {
            tries += 1
            let cx = (r() - 0.5) * 38, cz = (r() - 0.5) * 38
            let h = IslandTerrain.height(cx, cz)
            guard h > 0.72, IslandTerrain.grassAmount(cx, cz, h) > 0.6, (cx * cx + cz * cz).squareRoot() > 3.75 else { continue }
            var tall: Float = 1
            for (m, rad) in meadows {
                let d = simd_distance(SIMD2(cx, cz), m)
                if d < rad { tall = max(tall, 1 + 1.6 * (1 - (d / rad) * (d / rad))) }
            }
            let count = 4 + Int(r() * 3)
            for _ in 0..<count {
                let x = cx + (r() - 0.5) * 0.22, z = cz + (r() - 0.5) * 0.22
                let height = (0.16 + r() * 0.16) * tall
                out.append(Blade(base: SIMD4(x, IslandTerrain.height(x, z) - 0.02, z, r() * 2 * .pi),
                                 shape: SIMD4(0.03 * (0.8 + r() * 0.7), height, (r() - 0.5) * 0.35, (r() - 0.5) * 0.35),
                                 extra: SIMD4(1, 0, 0, 0)))
            }
        }
        return out
    }

    /// Same vertex layout as the compute kernel, without wind or push.
    private static func restVertex(_ b: Blade, _ k: Int) -> SIMD3<Float> {
        let t = Float(k / 2) * 0.5, side: Float = k % 2 == 0 ? -1 : 1
        let h = b.shape.y * b.extra.x, hw = b.shape.x * (1 - t * 0.9) * b.extra.x
        var p = SIMD3(b.base.x, b.base.y, b.base.z)
        p += SIMD3(cos(b.base.w), 0, -sin(b.base.w)) * side * hw
        p += SIMD3(b.shape.z * t * h, t * h, b.shape.w * t * h)
        return p
    }

    /// 16 tint columns × root→tip gradient (top row = tip).
    private static func registerTexture() {
        IslandTextures.register("grass-blades") {
            let w = 16, h = 32
            let root = IslandColor.rgb(0x5FA846), tip = IslandColor.rgb(0xC4EC8C)
            return IslandTextures.image(width: w, height: h) { x, y in
                let t = 1 - Float(y) / Float(h - 1)
                let k = pow(t, 0.8)
                let shade = 0.88 + IslandTerrain.hash(Float(x), 3) * 0.2
                let warm = (IslandTerrain.hash(Float(x), 11) - 0.5) * 0.06
                var c = (root + (tip - root) * k) * shade
                c.x += warm
                return IslandColor.hex(c)
            }
        }
    }
}
