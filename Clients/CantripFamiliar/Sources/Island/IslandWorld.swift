import CoreGraphics
import Foundation
import RealityKit
import simd
import UIKit

/// Static scenery: ground, sea, nature and sky are shared; the theme layer holds the Village's
/// plaza and lighthouse or the Fest's dance floor and main stage. Only lights and sky change with
/// the time of day.
@MainActor
final class IslandWorld {
    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey
    private typealias T = IslandTerrain

    let root = Entity()
    /// Lit-at-night parts: shown with emissive glow after dusk, pale glass during the day.
    let lightsDay = Entity()
    let lightsNight = Entity()
    let nightOnly = Entity()          // point lights, lighthouse beam, stars, moon
    /// Fest only: shown after dusk outside quiet hours (lasers, neon floor) or during them (silent disco).
    let partyOnly = Entity()
    let quietOnly = Entity()
    let skyDome: ModelEntity
    private(set) var trails: [IslandTrail] = []
    private(set) var theme: IslandTheme = .village
    /// Beach toys (shared by both themes).
    let beach: IslandBeach
    /// Interactive grass (nil when Metal compute isn't available).
    let grass: IslandGrass?

    // Theme layer: rebuilt when the theme changes. Its lights sit inside the shared light sets.
    private let themeLayer = Entity()
    private let themeDay = Entity(), themeNight = Entity(), themeNightOnly = Entity()
    private var buildingTheme = false

    /// Pip's home: the lighthouse (Village) or the main stage (Fest), same spot, level 1.
    static let lighthouseSite = SIMD2<Float>(-2.5, -13.2)
    static var lighthouseDoor: SIMD2<Float> {
        let s = lighthouseSite, dir = simd_normalize(-s)
        return s + dir * 1.55
    }
    /// Where Pip spins at night on the Fest's main stage (in front of the DJ booth).
    static var stageFront: SIMD2<Float> {
        let s = lighthouseSite, dir = simd_normalize(-s)
        return s + dir * 2.6
    }
    var pipHome: SIMD2<Float> { theme == .fest ? IslandWorld.stageFront : IslandWorld.lighthouseDoor }

    /// Obstacles walkers route around: (centre, radius).
    var obstacles: [(SIMD2<Float>, Float)] { baseObstacles + themeObstacles }
    private var baseObstacles: [(SIMD2<Float>, Float)] = []
    private var themeObstacles: [(SIMD2<Float>, Float)] = []
    private let month: Int

    init(month: Int, theme: IslandTheme = .village) {
        self.month = month
        IslandWorld.registerTextures()
        skyDome = IslandWorld.makeSkyDome()
        beach = IslandBeach()
        grass = IslandGrass()
        root.addChild(skyDome)
        root.addChild(lightsDay)
        root.addChild(lightsNight)
        root.addChild(nightOnly)
        root.addChild(partyOnly)
        root.addChild(quietOnly)
        root.addChild(themeLayer)
        lightsDay.addChild(themeDay)
        lightsNight.addChild(themeNight)
        nightOnly.addChild(themeNightOnly)
        trails = [IslandTrail(from: IslandWorld.lighthouseSite * 0.25, to: IslandWorld.lighthouseDoor)]
        buildGround()
        buildSea()
        buildNature()
        root.addChild(beach.root)
        for o in beach.obstacles { obstacle(o) }
        if let grass { root.addChild(grass.entity) }
        buildNightSky()
        buildThemeLayer(theme)
    }

    /// Keep grass off the plaza, paths, Pip's home, props, toys and the given building lots.
    func clearGrass(lots: [(SIMD2<Float>, Float)]) {
        guard let grass else { return }
        let props = obstacles.map { ($0.0, $0.1 * 0.8) }
        grass.clear(circles: props + lots + beach.clearings + [(IslandWorld.lighthouseSite, 2.4)], trails: trails)
    }

    /// Swap the themed scenery (shared ground, nature and sky stay).
    func setTheme(_ next: IslandTheme) {
        guard next != theme else { return }
        buildThemeLayer(next)
    }

    private func buildThemeLayer(_ next: IslandTheme) {
        theme = next
        for container in [themeLayer, themeDay, themeNight, themeNightOnly, partyOnly, quietOnly] {
            for child in Array(container.children) { child.removeFromParent() }
        }
        themeObstacles = []
        lasers = nil
        buildingTheme = true
        defer { buildingTheme = false }
        switch next {
        case .village:
            buildPlazaAndProps(december: month == 12)
            buildLighthouse()
            let b = IslandMeshBuilder()
            for (x, z, s) in [(Float(-1), Float(-14.6), Float(1.3)), (-4.2, -14.8, 1.0), (0.8, -12.8, 0.8)] { rock(b, x, z, s) }
            if let e = b.build(name: "lighthouse-rocks") { themeLayer.addChild(e) }
        case .fest:
            IslandFest.build(into: self, december: month == 12)
        }
    }

    /// Scenery entity for the current theme layer.
    func addThemed(_ e: Entity) { themeLayer.addChild(e) }

    /// Theme parts that swap with the light: `day` before dusk, `night` after.
    func addThemedLights(day: Entity?, night: Entity?) {
        if let day { themeDay.addChild(day) }
        if let night { themeNight.addChild(night) }
    }

    /// Fest laser fan (inside `partyOnly`); the scene turns it slowly while frames are drawn.
    var lasers: Entity?

    private func obstacle(_ o: (SIMD2<Float>, Float)) {
        if buildingTheme { themeObstacles.append(o) } else { baseObstacles.append(o) }
    }
    func addObstacle(_ c: SIMD2<Float>, _ r: Float) { obstacle((c, r)) }

    // MARK: textures

    private static var texturesRegistered = false
    static func registerTextures() {
        guard !texturesRegistered else { return }
        texturesRegistered = true
        IslandTextures.register("sea") {
            let n = 512, span: Float = 90
            return IslandTextures.image(width: n, height: n) { px, py in
                let x = (Float(px) / Float(n) - 0.5) * span, z = (Float(py) / Float(n) - 0.5) * span
                let d = (x * x + z * z).squareRoot() - T.edgeR(x, z)
                let c1 = IslandColor.rgb(0x8FEBDD), c2 = IslandColor.rgb(0x48C3D6), c3 = IslandColor.rgb(0x3C8FD0)
                var c = c1 + (c2 - c1) * T.smooth(0.5, 5, d)
                c += (c3 - c) * T.smooth(5, 22, d)
                return IslandColor.hex(c)
            }
        }
        IslandTextures.register("plaza") {
            IslandTextures.drawn(width: 512, height: 512) { g in
                g.setFillColor(UIColor(islandHex: 0xEFE4D2).cgColor)
                g.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
                let cols: [UInt32] = [0xF4EADB, 0xE9DCC6, 0xF1E3CC]
                var r: CGFloat = 40
                while r < 256 {
                    let n = Int(r / 7)
                    for i in 0..<n {
                        let a0 = CGFloat(i) / CGFloat(n) * .pi * 2, a1 = CGFloat(i + 1) / CGFloat(n) * .pi * 2
                        let p = CGMutablePath()
                        p.addArc(center: CGPoint(x: 256, y: 256), radius: r, startAngle: a0 + 0.02, endAngle: a1 - 0.02, clockwise: false)
                        p.addArc(center: CGPoint(x: 256, y: 256), radius: r - 30, startAngle: a1 - 0.02, endAngle: a0 + 0.02, clockwise: true)
                        p.closeSubpath()
                        g.addPath(p)
                        g.setFillColor(UIColor(islandHex: cols[(i + Int(r)) % 3]).cgColor)
                        g.fillPath()
                    }
                    r += 34
                }
            }
        }
        IslandTextures.register("lighthouse") {
            IslandTextures.image(width: 8, height: 96) { _, y in (y / 16) % 2 == 1 ? 0xE8655A : 0xFFF8EE }
        }
        IslandTextures.register("leaves") {
            // Dappled leaf clusters, near white so the canopy colour tints it.
            IslandTextures.drawn(width: 128, height: 128) { g in
                g.setFillColor(UIColor(white: 0.95, alpha: 1).cgColor)
                g.fill(CGRect(x: 0, y: 0, width: 128, height: 128))
                for i in 0..<140 {
                    let fi = Float(i)
                    let x = CGFloat(T.hash(fi, 1) * 128), y = CGFloat(T.hash(fi, 2) * 128)
                    let w = CGFloat(5 + T.hash(fi, 3) * 7), a = CGFloat(T.hash(fi, 4)) * .pi
                    let shade = i % 3 == 0 ? 1.0 : 0.8 + CGFloat(T.hash(fi, 5)) * 0.08
                    g.saveGState()
                    g.translateBy(x: x, y: y)
                    g.rotate(by: a)
                    g.setFillColor(UIColor(white: shade, alpha: 1).cgColor)
                    g.fillEllipse(in: CGRect(x: -w / 2, y: -w / 4, width: w, height: w / 2))
                    g.restoreGState()
                }
            }
        }
        IslandTextures.register("umbrella") {
            IslandTextures.image(width: 64, height: 4) { x, _ in (x / 8) % 2 == 1 ? 0xFFFFFF : 0xFF7A66 }
        }
        IslandTextures.register("umbrella-blue") {
            IslandTextures.image(width: 64, height: 4) { x, _ in (x / 8) % 2 == 1 ? 0xFFFFFF : 0x6FB6FF }
        }
    }

    /// Ground colour map: grass stripes, sand, wet sand and painted dirt trails.
    private static func groundImage(trails: [IslandTrail]) -> CGImage? {
        let n = 640, span: Float = 76
        // Rasterise trails into a mask first.
        var mask = [Float](repeating: 0, count: n * n)
        for trail in trails {
            for k in 0...240 {
                let p = trail.point(Float(k) / 240)
                let cx = Int((p.x / span + 0.5) * Float(n)), cy = Int((p.y / span + 0.5) * Float(n))
                let rad = 5
                for dy in -rad...rad {
                    for dx in -rad...rad where (0..<n).contains(cx + dx) && (0..<n).contains(cy + dy) {
                        let d = Float(dx * dx + dy * dy).squareRoot() / Float(rad)
                        let i = (cy + dy) * n + cx + dx
                        mask[i] = max(mask[i], T.smooth(1, 0.55, d))
                    }
                }
            }
        }
        let grassA = IslandColor.rgb(0x8FD16C), grassB = IslandColor.rgb(0x7CC45E)
        let sand = IslandColor.rgb(0xF6E2B3), wet = IslandColor.rgb(0xE4C994), dirt = IslandColor.rgb(0xE6CC98)
        return IslandTextures.image(width: n, height: n) { px, py in
            let x = (Float(px) / Float(n) - 0.5) * span, z = (Float(py) / Float(n) - 0.5) * span
            let h = T.height(x, z)
            let gm = T.grassAmount(x, z, h)
            let stripe = (sin(x * 1.3 + z * 0.7) * 0.5 + 0.5) * 0.5 + T.hash(floor(x), floor(z)) * 0.5
            let speck = T.hash(floor(x * 9), floor(z * 9)) * 0.06 - 0.03
            let gc = grassA + (grassB - grassA) * (stripe * 0.6) + speck
            let sc = sand + (wet - sand) * T.smooth(0.25, -0.2, h)
            var c = sc + (gc - sc) * gm
            c += (dirt - c) * mask[py * n + px] * gm
            return IslandColor.hex(c)
        }
    }

    /// Repaint trails (new buildings in later phases add paths).
    func setTrails(_ next: [IslandTrail]) {
        guard next != trails else { return }
        trails = next
        if let img = IslandWorld.groundImage(trails: trails) { IslandTextures.update("ground", image: img) }
    }

    // MARK: ground & sea

    private func buildGround() {
        let trails = self.trails
        IslandTextures.register("ground") { IslandWorld.groundImage(trails: trails) }
        let n = 150, span: Float = 76
        var g = IslandGeo()
        for j in 0...n {
            for i in 0...n {
                let x = (Float(i) / Float(n) - 0.5) * span, z = (Float(j) / Float(n) - 0.5) * span
                g.positions.append(SIMD3(x, T.height(x, z), z))
                g.uvs.append(SIMD2(Float(i) / Float(n), 1 - Float(j) / Float(n)))
            }
        }
        let row = UInt32(n + 1)
        for j in 0..<UInt32(n) {
            for i in 0..<UInt32(n) {
                let a = j * row + i, b = a + 1, c = a + row, d = c + 1
                g.indices.append(contentsOf: [a, c, b, b, c, d])
            }
        }
        g.normals = Array(repeating: SIMD3(0, 1, 0), count: g.positions.count)
        g.recomputeNormals()
        let b = IslandMeshBuilder()
        b.add(g, K.texture("ground"))
        if let e = b.build(name: "ground") { root.addChild(e) }
    }

    private func buildSea() {
        let b = IslandMeshBuilder()
        var plane = IslandGeo()
        let n = 2, span: Float = 90
        for j in 0...n {
            for i in 0...n {
                plane.positions.append(SIMD3((Float(i) / Float(n) - 0.5) * span, 0, (Float(j) / Float(n) - 0.5) * span))
                plane.normals.append(SIMD3(0, 1, 0))
                plane.uvs.append(SIMD2(Float(i) / Float(n), 1 - Float(j) / Float(n)))
            }
        }
        let row = UInt32(n + 1)
        for j in 0..<UInt32(n) { for i in 0..<UInt32(n) { let a = j * row + i; plane.indices.append(contentsOf: [a, a + row, a + 1, a + 1, a + row, a + row + 1]) } }
        b.add(plane, K.texture("sea"))
        // Deep water ring to the horizon.
        var ring = IslandGeo()
        for k in 0...48 {
            let a = Float(k) / 48 * 2 * .pi
            for r: Float in [44, 600] {
                ring.positions.append(SIMD3(cos(a) * r, -0.01, sin(a) * r)); ring.normals.append(SIMD3(0, 1, 0)); ring.uvs.append(.zero)
            }
        }
        for k in 0..<UInt32(48) { let a = k * 2; ring.indices.append(contentsOf: [a, a + 1, a + 2, a + 1, a + 3, a + 2]) }
        b.add(ring, K.glossy(0x3C8FD0))
        // Foam bands hugging the shore.
        for (d0, d1, op, y) in [(Float(0.05), Float(0.45), Float(0.85), Float(0.02)), (1.0, 1.25, 0.45, 0.015)] {
            var foam = IslandGeo()
            let steps = 200
            for i in 0...steps {
                let a = Float(i) / Float(steps) * 2 * .pi
                let w = 0.6 + 0.4 * sin(a * 17)
                let inner = T.shore(angle: a, offset: d0), outer = T.shore(angle: a, offset: d0 + (d1 - d0) * w)
                foam.positions.append(SIMD3(inner.x, y, inner.y)); foam.positions.append(SIMD3(outer.x, y, outer.y))
                foam.normals.append(SIMD3(0, 1, 0)); foam.normals.append(SIMD3(0, 1, 0))
                foam.uvs.append(.zero); foam.uvs.append(.zero)
            }
            for i in 0..<UInt32(steps) { let a = i * 2; foam.indices.append(contentsOf: [a, a + 1, a + 2, a + 1, a + 3, a + 2]) }
            b.add(foam, K.clear(0xFFFFFF, op))
        }
        if let e = b.build(name: "sea") { root.addChild(e) }
    }

    // MARK: plaza & props

    private func buildPlazaAndProps(december: Bool) {
        let b = IslandMeshBuilder()
        let y = T.height(0, 0)
        b.add(S.cylinder(3.4, 3.5, 0.24, 64), K.toon(0xD9CDBB), at: SIMD3(0, y - 0.04, 0))
        b.add(S.disc(3.4, 64), K.texture("plaza"), at: SIMD3(0, y + 0.081, 0))
        let fy = y + 0.08
        b.add(S.cylinder(0.85, 0.92, 0.4, 32), K.toon(0xD9CDBB), at: SIMD3(-0.6, fy + 0.2, -0.9))
        b.add(S.cylinder(0.75, 0.75, 0.05, 32), K.glossy(0x7FD9E6), at: SIMD3(-0.6, fy + 0.38, -0.9))
        b.add(S.cylinder(0.1, 0.14, 0.7, 12), K.toon(0xD9CDBB), at: SIMD3(-0.6, fy + 0.7, -0.9))
        b.add(S.cylinder(0.32, 0.18, 0.12, 20), K.toon(0xD9CDBB), at: SIMD3(-0.6, fy + 1.05, -0.9))
        obstacle((SIMD2(-0.6, -0.9), 1.15))
        // notice board
        let nb = S.translation(1.9, fy, -1.9) * S.rotationY(-0.5)
        for s: Float in [-1, 1] { b.add(S.roundedBox(0.1, 1.6, 0.1, 0.03), K.toon(0x8A5E3C), at: SIMD3(s * 0.6, 0.8, 0), parent: nb) }
        b.add(S.roundedBox(1.3, 0.85, 0.07, 0.03), K.toon(0xD2A06B), at: SIMD3(0, 1.2, 0.03), parent: nb)
        b.add(S.roundedBox(1.55, 0.08, 0.45, 0.03), K.toon(0x7A5236), at: SIMD3(0, 1.72, 0.05), rotation: S.rotationX(-0.2), parent: nb)
        for (dx, dy, c) in [(Float(-0.35), Float(0.15), UInt32(0xFFE27A)), (0.05, 0.2, 0x9FD4FF), (0.38, -0.1, 0xFF9FC5), (-0.12, -0.15, 0xB8F0C2)] {
            b.add(S.box(0.24, 0.24, 0.01), K.toon(c), at: SIMD3(dx, 1.2 + dy, 0.075), parent: nb)
        }
        obstacle((SIMD2(1.9, -1.9), 0.8))
        for (x, z) in [(Float(2.6), Float(2.6)), (-2.8, 2.4), (2.2, -3.0), (-3.2, -2.0)] { lamp(b, x, z) }
        bench(b, 0.4, 3.0, .pi)
        bench(b, -3.0, 0.4, .pi / 2 + 0.2)
        fence(b, [SIMD2(-8.6, -6.6), SIMD2(-4.8, -6.6), SIMD2(-4.8, -10.8)])
        fence(b, [SIMD2(6.8, 7.4), SIMD2(3.6, 7.4)])
        if december { christmasTree(b, 0.5, -2.8) }
        campfire(b, 7.2, 11.6)
        let shade = T.shore(angle: IslandBeach.deg(120), offset: -2.2)   // beside the toys
        umbrella(b, shade.x, shade.y, "umbrella")
        umbrella(b, 12.0, -8.4, "umbrella-blue")
        crates(b, 4.0, -5.6)
        crates(b, -9.6, 1.6)
        signpost(b, -1.9, 2.6)
        // shells on the beach
        for i in 0..<14 {
            let a = T.hash(Float(i), 31) * 6.28
            let p = T.shore(angle: a, offset: -0.8 - T.hash(Float(i), 4) * 1.8)
            b.add(S.cone(0.07, 0.08, 6), K.toon([0xFFC2C2, 0xFFF1D6, 0xF7B37A][i % 3]), at: SIMD3(p.x, T.height(p.x, p.y) + 0.03, p.y))
        }
        // fish shadows
        for i in 0..<6 {
            let a = T.hash(Float(i), 51) * 6.28
            let p = T.shore(angle: a, offset: 3 + T.hash(Float(i), 2) * 4)
            b.add(S.disc(0.35, 16), K.clear(0x1F5C7A, 0.35), at: SIMD3(p.x, 0.01, p.y), scale: SIMD3(1, 1, 0.45))
        }
        if let e = b.build(name: "props") { themeLayer.addChild(e) }
    }

    private func lamp(_ b: IslandMeshBuilder, _ x: Float, _ z: Float) {
        let y = T.height(x, z), base = S.translation(x, y, z)
        b.add(S.cylinder(0.04, 0.06, 1.5, 8), K.toon(0x3E3A3A), at: SIMD3(0, 0.75, 0), parent: base)
        b.add(S.roundedBox(0.22, 0.26, 0.22, 0.04), K.toon(0x3E3A3A), at: SIMD3(0, 1.6, 0), parent: base)
        b.add(S.cone(0.17, 0.12, 4), K.toon(0x3E3A3A), at: SIMD3(0, 1.79, 0), rotation: S.rotationY(.pi / 4), parent: base)
        addLight(bulb: S.sphere(0.085, 12, 8), at: SIMD3(x, y + 1.6, z), dayColor: 0xFFF1D0, nightColor: 0xFFD27A,
                 point: (0xFFC870, 9000, 7))
        let halo = IslandMeshBuilder()
        halo.add(S.sphere(0.3, 14, 10), K.clear(0xFFD27A, 0.28), at: .zero)
        if let h = halo.build(name: "lamp-halo") { h.position = SIMD3(x, y + 1.6, z); themeNight.addChild(h) }
        obstacle((SIMD2(x, z), 0.35))
    }

    /// Adds a bulb to the day/night light sets plus an optional point light shown after dusk.
    func addLight(bulb: IslandGeo, at p: SIMD3<Float>, dayColor: UInt32, nightColor: UInt32, point: (UInt32, Float, Float)?) {
        let day = IslandMeshBuilder(), night = IslandMeshBuilder()
        day.add(bulb, K.unlit(dayColor), at: .zero)
        night.add(bulb, K.unlit(nightColor), at: .zero)
        if let d = day.build(name: "bulb-day") { d.position = p; (buildingTheme ? themeDay : lightsDay).addChild(d) }
        if let n = night.build(name: "bulb-night") { n.position = p; (buildingTheme ? themeNight : lightsNight).addChild(n) }
        if let point {
            let light = PointLight()
            light.light.color = UIColor(islandHex: point.0)
            light.light.intensity = point.1
            light.light.attenuationRadius = point.2
            light.position = p - SIMD3(0, 0.05, 0)
            (buildingTheme ? themeNightOnly : nightOnly).addChild(light)
        }
    }

    private func bench(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ ry: Float) {
        let base = S.translation(x, T.height(x, z), z) * S.rotationY(ry)
        let w = K.toon(0xB9824E)
        b.add(S.roundedBox(1.1, 0.06, 0.34, 0.02), w, at: SIMD3(0, 0.36, 0), parent: base)
        b.add(S.roundedBox(1.1, 0.24, 0.05, 0.02), w, at: SIMD3(0, 0.55, -0.16), parent: base)
        for s: Float in [-1, 1] { b.add(S.box(0.06, 0.36, 0.3), K.toon(0x5B4636), at: SIMD3(s * 0.45, 0.18, 0), parent: base) }
        obstacle((SIMD2(x, z), 0.65))
    }

    private func fence(_ b: IslandMeshBuilder, _ pts: [SIMD2<Float>]) {
        let post = K.toon(0xF4EBDD)
        for i in 0..<(pts.count - 1) {
            let p0 = pts[i], p1 = pts[i + 1], len = simd_length(p1 - p0), n = Int(ceil(len / 0.6))
            for k in 0...n {
                let p = p0 + (p1 - p0) * Float(k) / Float(n)
                b.add(S.roundedBox(0.09, 0.5, 0.09, 0.02), post, at: SIMD3(p.x, T.height(p.x, p.y) + 0.25, p.y))
            }
            let mid = (p0 + p1) / 2
            for y: Float in [0.18, 0.38] {
                b.add(S.roundedBox(len, 0.05, 0.04, 0.015), post, at: SIMD3(mid.x, T.height(mid.x, mid.y) + y, mid.y), rotation: S.rotationY(-atan2(p1.y - p0.y, p1.x - p0.x)))
            }
        }
    }

    private func christmasTree(_ b: IslandMeshBuilder, _ x: Float, _ z: Float) {
        let y = T.height(x, z) + 0.12, base = S.translation(x, y, z)
        b.add(S.cylinder(0.4, 0.45, 0.3, 16), K.toon(0xB5553A), at: SIMD3(0, 0.15, 0), parent: base)
        b.add(S.cylinder(0.08, 0.1, 0.4, 8), K.toon(0x8A5E3C), at: SIMD3(0, 0.45, 0), parent: base)
        for (r, h, yy) in [(Float(0.75), Float(0.9), Float(0.9)), (0.58, 0.8, 1.45), (0.4, 0.65, 1.95)] {
            b.add(S.cone(r, h, 12), K.toon(0x2F8A4E), at: SIMD3(0, yy, 0), parent: base)
        }
        let cols: [UInt32] = [0xFF5A5A, 0xFFD24D, 0x6FB6FF, 0xFFFFFF, 0xFF8FD0]
        for i in 0..<26 {
            let yy = 0.6 + Float(i) / 26 * 1.6, r = 0.7 * (1 - (yy - 0.5) / 1.9) + 0.02, a = Float(i) * 2.4
            b.add(S.sphere(0.045, 6, 4), K.unlit(cols[i % 5]), at: SIMD3(cos(a) * r, yy, sin(a) * r), parent: base)
        }
        b.add(S.octahedron(0.13), K.unlit(0xFFE066), at: SIMD3(0, 2.38, 0), scale: SIMD3(1, 1, 0.4), parent: base)
        for i in 0..<3 {
            b.add(S.roundedBox(0.22, 0.18, 0.22, 0.03), K.toon([0xD8342C, 0x4C6FA8, 0xF2C94C][i]), at: SIMD3(-0.5 + Float(i) * 0.45, 0.4, 0.45), parent: base)
        }
        addLight(bulb: S.sphere(0.001, 4, 3), at: SIMD3(x, y + 1.2, z), dayColor: 0xFFFFFF, nightColor: 0xFFFFFF, point: (0xFFB86B, 700, 5))
        obstacle((SIMD2(x, z), 0.75))
    }

    private func campfire(_ b: IslandMeshBuilder, _ x: Float, _ z: Float) {
        let y = T.height(x, z), base = S.translation(x, y, z)
        for i in 0..<8 {
            let a = Float(i) / 8 * .pi * 2
            b.add(S.blob(0.12, seed: Float(i)), K.toon(0x9B9488), at: SIMD3(cos(a) * 0.42, 0.05, sin(a) * 0.42), parent: base)
        }
        for i in 0..<3 {
            b.add(S.cylinder(0.06, 0.06, 0.6, 8), K.toon(0x7A5236), at: SIMD3(0, 0.12, 0), rotation: S.euler(.pi / 2 - 0.4, Float(i) * 2.1, 0), parent: base)
        }
        b.add(S.cone(0.16, 0.45, 10), K.unlit(0xFFB347), at: SIMD3(0, 0.32, 0), parent: base)
        b.add(S.cone(0.09, 0.3, 8), K.unlit(0xFFF0A0), at: SIMD3(0, 0.28, 0.02), parent: base)
        for (lx, lz, ry) in [(Float(0.95), Float(0.2), Float(1.4)), (-0.7, 0.75, -0.6)] {
            b.add(S.cylinder(0.13, 0.13, 0.8, 10), K.toon(0x8A5E3C), at: SIMD3(lx, 0.13, lz), rotation: S.euler(0, ry, .pi / 2), parent: base)
        }
        addLight(bulb: S.sphere(0.001, 4, 3), at: SIMD3(x, y + 0.5, z), dayColor: 0xFFFFFF, nightColor: 0xFFFFFF, point: (0xFF9A4A, 1100, 7))
    }

    private func umbrella(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ tex: String) {
        let base = S.translation(x, T.height(x, z), z)
        b.add(S.cylinder(0.03, 0.03, 1.8, 6), K.toon(0xFFFFFF), at: SIMD3(0, 0.9, 0), rotation: S.rotationZ(0.12), parent: base)
        b.add(S.cone(1.0, 0.45, 16, openEnded: true), K.texture(tex), at: SIMD3(0.1, 1.8, 0), parent: base)
        b.add(S.roundedBox(0.7, 0.02, 1.3, 0.01), K.toon(0x6FB6FF), at: SIMD3(0.8, 0.02, 0.4), rotation: S.rotationY(0.4), parent: base)
    }

    private func crates(_ b: IslandMeshBuilder, _ x: Float, _ z: Float) {
        let base = S.translation(x, T.height(x, z), z) * S.rotationY(T.hash(x, z) * 6)
        let wm = K.toon(0xC28E58)
        b.add(S.roundedBox(0.5, 0.45, 0.5, 0.04), wm, at: SIMD3(0, 0.22, 0), parent: base)
        b.add(S.roundedBox(0.45, 0.4, 0.45, 0.04), wm, at: SIMD3(0.55, 0.2, 0.1), parent: base)
        b.add(S.roundedBox(0.42, 0.38, 0.42, 0.04), wm, at: SIMD3(0.2, 0.64, 0.05), parent: base)
        b.add(S.cylinder(0.24, 0.24, 0.6, 14), K.toon(0x9C6B45), at: SIMD3(-0.5, 0.3, 0.3), parent: base)
        for yy: Float in [0.12, 0.48] { b.add(S.torus(0.245, 0.015, 6, 20), K.toon(0x555555), at: SIMD3(-0.5, yy, 0.3), rotation: S.rotationX(.pi / 2), parent: base) }
        b.add(S.sphere(0.18, 12, 10), K.toon(0xF08A24), at: SIMD3(0.7, 0.55, 0.15), scale: SIMD3(1, 0.8, 1), parent: base)
        obstacle((SIMD2(x, z), 1.0))
    }

    private func signpost(_ b: IslandMeshBuilder, _ x: Float, _ z: Float) {
        let base = S.translation(x, T.height(x, z), z)
        b.add(S.cylinder(0.05, 0.06, 1.7, 8), K.toon(0x8A5E3C), at: SIMD3(0, 0.85, 0), parent: base)
        for (yy, ry) in [(Float(1.45), Float(0.5)), (1.2, -0.6), (0.95, 1.9)] {
            b.add(S.roundedBox(0.75, 0.18, 0.05, 0.03), K.toon(0xC99A68), at: SIMD3(cos(ry) * 0.3, yy, -sin(ry) * 0.3), rotation: S.rotationY(ry), parent: base)
        }
        obstacle((SIMD2(x, z), 0.4))
    }

    // MARK: lighthouse (Pip's home)

    private func buildLighthouse() {
        let site = IslandWorld.lighthouseSite
        let face = atan2(-site.x, -site.y) + 0.0
        let base = S.translation(site.x, T.height(site.x, site.y) - 0.02, site.y) * S.rotationY(face)
        let b = IslandMeshBuilder()
        b.add(S.cylinder(1.25, 1.4, 0.4, 32), K.toon(0xD9CDBB), at: SIMD3(0, 0.2, 0), parent: base)
        b.add(S.cylinder(0.72, 1.0, 4.8, 32), K.texture("lighthouse"), at: SIMD3(0, 2.8, 0), parent: base)
        b.add(S.cylinder(0.98, 0.98, 0.14, 32), K.toon(0x3F5B78), at: SIMD3(0, 5.25, 0), parent: base)
        b.add(S.cone(0.72, 0.65, 20), K.toon(0xE8655A), at: SIMD3(0, 6.4, 0), parent: base)
        b.add(S.sphere(0.1, 10, 8), K.toon(0xF2C94C), at: SIMD3(0, 6.78, 0), parent: base)
        b.add(S.roundedBox(0.5, 0.9, 0.1, 0.04), K.toon(0x3F5B78), at: SIMD3(0, 0.85, 0.95), rotation: S.rotationX(-0.2), parent: base)
        for s: Float in [-1, 1] {
            b.add(S.cylinder(0.03, 0.03, 0.75, 6), K.toon(0x3F5B78), at: SIMD3(s * 0.5, 5.7, 0), parent: base)
            b.add(S.cylinder(0.03, 0.03, 0.75, 6), K.toon(0x3F5B78), at: SIMD3(0, 5.7, s * 0.5), parent: base)
        }
        if let e = b.build(name: "lighthouse") { themeLayer.addChild(e) }
        let top = base * SIMD4<Float>(0, 5.7, 0, 1)
        addLight(bulb: S.cylinder(0.5, 0.5, 0.75, 20), at: SIMD3(top.x, top.y, top.z), dayColor: 0xFFF4DC, nightColor: 0xFFF0B0,
                 point: (0xFFD890, 6000, 18))
        // Beam (night only)
        let beam = IslandMeshBuilder()
        beam.add(S.cone(1.3, 10, 24, openEnded: true), K.clear(0xFFC860, 0.06), at: SIMD3(0, 0, 0), scale: SIMD3(0.7, 0.6, 0.7))
        if let e = beam.build(name: "beam") {
            e.position = SIMD3(top.x, top.y, top.z)
            e.orientation = simd_quatf(angle: -.pi / 2 + 0.12, axis: SIMD3(1, 0, 0)) * simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
            themeNightOnly.addChild(e)
        }
        obstacle((site, 1.6))
    }

    // MARK: nature

    private func buildNature() {
        let b = IslandMeshBuilder()
        let palms: [(Float, Float, Float, Float, Float)] = [(-14, 4, 1.05, 0.4, 0.2), (-13.5, -4.5, 1.0, 0.3, 1.5), (12.5, 6, 1.1, 0.45, 3.5), (14, -1, 0.95, 0.35, 2.2), (12.8, 9.6, 1.05, 0.4, 4.4),
                                                            (-10.2, 13.1, 1.0, 0.35, 5.1), (-10.5, -12, 1.0, 0.3, 2.9), (10.5, -10.5, 1.0, 0.4, 1.1), (15, -7, 0.9, 0.3, 4.0), (-16, 0.5, 0.95, 0.4, 5.8)]
        for p in palms { palm(b, p.0, p.1, p.2, p.3, p.4) }
        let trees: [(Float, Float, Float, String, Int)] = [(-4.5, -5.6, 1.0, "round", 1), (2.6, -4.4, 0.85, "round", 2), (11.6, 5.4, 0.9, "pine", 0), (-11, -5, 0.95, "round", 1),
                                                           (-3.6, -2.6, 1.25, "round", 2), (8.6, -7.8, 1.0, "pine", 0), (-5.5, 9.6, 0.85, "round", 1), (1.8, 11.2, 0.85, "pine", 0),
                                                           (-11.3, 1, 0.9, "round", 0), (5.4, -11.2, 0.95, "pine", 0), (-8.6, 9.8, 0.8, "pine", 0), (10.6, -1.8, 0.8, "round", 1),
                                                           (-9.2, -4.8, 0.9, "round", 0), (-12.0, 8.6, 0.95, "round", 1), (12.4, 1.0, 0.9, "pine", 0),
                                                           (2.4, -13.8, 0.85, "pine", 0)]
        for t in trees { tree(b, t.0, t.1, t.2, t.3, t.4) }
        let bushes: [(Float, Float, UInt32?)] = [(3.0, 3.0, 0xFF8FB8), (-3.5, 3.6, 0xFFE066), (6.4, 5.4, 0xFFFFFF), (-6.0, -0.2, nil), (2.8, -2.6, 0xC59BFF), (-2.6, -9.6, nil), (7.2, -1.2, 0xFF8FB8)]
        for bu in bushes { bush(b, bu.0, bu.1, 0.9, bu.2) }
        for (x, z, n, r) in [(Float(-3.8), Float(1.2), 30, Float(1.0)), (3.4, 4.6, 26, 0.9), (-6.0, -6.4, 26, 0.9), (6.6, 6.6, 24, 0.8)] { flowerBed(b, x, z, n, r) }
        for i in 0..<18 where T.hash(Float(i), 9) < 0.5 {
            let a = Float(i) / 18 * .pi * 2 + T.hash(Float(i), 2) * 0.3
            let p = T.shore(angle: a, offset: 0.6 + T.hash(Float(i), 5) * 1.2)
            rock(b, p.x, p.y, 0.5 + T.hash(Float(i), 7) * 0.7)
        }
        for (x, y, z, s) in [(Float(-30), Float(14), Float(-40), Float(3)), (20, 16, -50, 3.6), (45, 13, -10, 2.6), (-50, 15, 5, 3)] { cloud(b, x, y, z, s) }
        if let e = b.build(name: "nature") { root.addChild(e) }
    }

    private func canopy(_ b: IslandMeshBuilder, _ base: simd_float4x4, _ cy: Float, _ r: Float, _ cols: [UInt32], _ seed: Float) {
        // Filled core plus 26 overlapping leaf lobes (dark underneath, light on top), leaf-textured.
        let flat: Float = 0.86, lobes = 26
        b.add(S.blob(r * 0.95, seed: seed), K.texture("leaves", tint: cols[0]), at: SIMD3(0, cy, 0), scale: SIMD3(1, flat, 1), parent: base)
        for i in 0..<lobes {
            let y = 1 - (Float(i) + 0.5) / Float(lobes) * 1.6, rr = max(0, 1 - y * y).squareRoot(), th = Float(i) * 2.39996 + seed
            let lr = r * (0.45 + T.hash(Float(i), seed) * 0.17)
            let col = y > 0.35 ? cols[2] : y > -0.2 ? cols[1] : cols[0]
            b.add(S.blob(lr, seed: seed + Float(i), 10, 8), K.texture("leaves", tint: col), at: SIMD3(cos(th) * rr * r * 0.82, cy + y * r * 0.74 * flat, sin(th) * rr * r * 0.82),
                  scale: SIMD3(1, 0.88, 1), parent: base)
        }
    }

    private func tree(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ s: Float, _ kind: String, _ fruit: Int) {
        let base = S.translation(x, T.height(x, z) - 0.05, z) * S.rotationY(T.hash(x, z) * 6) * S.scale(s, s, s)
        let bark = K.toon(0x8A5E3C)
        b.add(S.cylinder(0.12, 0.19, 1.2, 10), bark, at: SIMD3(0, 0.6, 0), parent: base)
        for i in 0..<5 {
            let a = Float(i) * 1.26
            b.add(S.cone(0.07, 0.35, 6), bark, at: SIMD3(cos(a) * 0.17, 0.06, sin(a) * 0.17), rotation: S.euler(sin(a) * 1.2, 0, -cos(a) * 1.2), parent: base)
        }
        obstacle((SIMD2(x, z), 0.5 * s))
        if kind == "pine" {
            let cs: [UInt32] = [0x2F7F4A, 0x3A9156, 0x47A562]
            for (k, t) in [(Float(1.02), Float(0.72), Float(0.9)), (0.9, 0.7, 1.2), (0.77, 0.66, 1.5), (0.63, 0.62, 1.8), (0.48, 0.58, 2.1), (0.32, 0.52, 2.4)].enumerated() {
                var cone = S.cone(t.0, t.1, 18)
                for i in cone.positions.indices where cone.positions[i].y < -t.1 / 2 + 0.01 {
                    let fi = Float(i)
                    cone.positions[i] = SIMD3(cone.positions[i].x * (1 + sin(fi * 2.3) * 0.12), cone.positions[i].y - 0.08 * (1 + sin(fi * 1.7)),
                                              cone.positions[i].z * (1 + cos(fi * 1.9) * 0.12))
                }
                b.add(cone, K.toon(cs[k % 3]), at: SIMD3(0, t.2, 0), parent: base)
            }
            return
        }
        let cols: [UInt32] = fruit == 2 ? [0xF2A8C4, 0xFFC2D9, 0xFFDCEA] : [0x3F9A4C, 0x55B457, 0x74C966]
        for (a, tilt) in [(Float(0.6), Float(0.75)), (2.7, 0.7), (4.6, 0.8)] {
            b.add(S.cylinder(0.04, 0.07, 0.6, 6), bark, at: SIMD3(cos(a) * 0.16, 1.25, sin(a) * 0.16),
                  rotation: S.rotationY(-a) * S.rotationZ(-tilt), parent: base)
        }
        canopy(b, base, 1.8, 0.9, cols, floor(x * 3 + z))
        if fruit == 1 {
            for i in 0..<9 {
                let a = Float(i) * 2.2, el = -0.2 + Float(i % 3) * 0.35
                b.add(S.sphere(0.075, 10, 8), K.toon(0xFF8A3D), at: SIMD3(cos(a) * 0.86 * cos(el), 1.75 + sin(el) * 0.62, sin(a) * 0.86 * cos(el)), parent: base)
            }
        }
        if fruit == 2 {
            for i in 0..<10 {
                let a = Float(i) * 2.1
                b.add(S.disc(0.05, 5), K.toon(0xFFB3CE), at: SIMD3(cos(a) * (0.6 + Float(i % 3) * 0.35), 0.03, sin(a) * (0.6 + Float(i % 3) * 0.3)), parent: base)
            }
        }
    }

    private static let frond: IslandGeo = {
        // Leaf blade: tapered strip curving down (ShapeGeometry + z = -0.22 y^2).
        var g = IslandGeo()
        let steps = 10
        for i in 0...steps {
            let t = Float(i) / Float(steps), y = t * 1.6
            let w = 0.32 * sin(t * .pi) * (1 - t * 0.6) + 0.06 * t
            for s: Float in [-1, 1] {
                g.positions.append(SIMD3(s * w, y, -0.22 * y * y)); g.normals.append(SIMD3(0, 0, 1)); g.uvs.append(SIMD2((s + 1) / 2, t))
            }
        }
        for i in 0..<UInt32(steps) {
            let a = i * 2
            g.indices.append(contentsOf: [a, a + 1, a + 2, a + 1, a + 3, a + 2, a, a + 2, a + 1, a + 1, a + 2, a + 3])
        }
        g.recomputeNormals()
        return g
    }()

    private func palm(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ s: Float, _ lean: Float, _ rot: Float) {
        let base = S.translation(x, T.height(x, z) - 0.05, z) * S.rotationY(rot) * S.scale(s, s, s)
        var px: Float = 0, py: Float = 0
        for i in 0..<7 {
            let t = Float(i) / 7, nx = sin(t * 1.4) * lean * 1.1, ny = Float(i + 1) * 0.36
            b.add(S.cylinder(0.12 - t * 0.03, 0.15 - t * 0.03, 0.34, 10), K.toon(i % 2 == 1 ? 0xB8875A : 0xA4774C),
                  at: SIMD3((px + nx) / 2, (py + ny) / 2, 0), rotation: S.rotationZ(-atan2(nx - px, ny - py)), parent: base)
            px = nx; py = ny
        }
        for k in 0..<7 {
            b.add(IslandWorld.frond, K.toon(0x52B04E), at: SIMD3(px, py, 0), rotation: S.rotationY(Float(k) / 7 * .pi * 2) * S.rotationX(1.15), parent: base)
        }
        for (a, c) in [(Float(0.1), Float(0)), (-0.08, 0.08), (0, -0.1)] {
            b.add(S.sphere(0.1, 10, 8), K.toon(0x8C6A3E), at: SIMD3(px + a, py - 0.12, c), parent: base)
        }
        obstacle((SIMD2(x, z), 0.35))
    }

    private func bush(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ s: Float, _ flower: UInt32?) {
        let base = S.translation(x, T.height(x, z), z) * S.scale(s, s, s)
        let cols: [UInt32] = [0x3F9A4C, 0x4FA94E, 0x66BE5C]
        let lobes: [(Float, Float, Float, Float, Int)] = [(0, 0.24, 0, 0.32, 1), (0.28, 0.17, 0.05, 0.25, 0), (-0.26, 0.18, 0.02, 0.26, 0), (0.12, 0.36, -0.1, 0.22, 2),
                                                          (-0.12, 0.34, 0.12, 0.21, 2), (0.05, 0.14, 0.26, 0.2, 1), (-0.05, 0.15, -0.26, 0.21, 0),
                                                          (0.22, 0.3, 0.18, 0.18, 2), (-0.24, 0.29, -0.14, 0.18, 1), (0.0, 0.44, 0.0, 0.19, 2)]
        for (k, l) in lobes.enumerated() { b.add(S.blob(l.3, seed: Float(k) + z, 10, 8), K.texture("leaves", tint: cols[l.4]), at: SIMD3(l.0, l.1, l.2), parent: base) }
        if let flower {
            for i in 0..<7 {
                let a = Float(i) * 0.9
                b.add(S.sphere(0.05, 8, 6), K.toon(flower), at: SIMD3(cos(a) * 0.3, 0.3 + Float(i % 2) * 0.12, sin(a) * 0.22 + 0.08), parent: base)
            }
        }
        obstacle((SIMD2(x, z), 0.45 * s))
    }

    private func flowerBed(_ b: IslandMeshBuilder, _ cx: Float, _ cz: Float, _ n: Int, _ rad: Float) {
        let cols: [UInt32] = [0xFF8FB8, 0xFFE066, 0xFFFFFF, 0xC59BFF, 0xFF7A5C]
        let head = S.sphere(0.07, 8, 6), stem = S.cylinder(0.012, 0.012, 0.2, 4)
        for i in 0..<n {
            let a = T.hash(Float(i), cx) * 6.28, r = T.hash(cz, Float(i)).squareRoot() * rad
            let x = cx + cos(a) * r, z = cz + sin(a) * r, y = T.height(x, z)
            b.add(stem, K.toon(0x4E9E44), at: SIMD3(x, y + 0.1, z))
            b.add(head, K.toon(cols[i % cols.count]), at: SIMD3(x, y + 0.21, z), scale: SIMD3(1, 0.7, 1))
        }
    }

    private func rock(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ s: Float) {
        b.add(S.blob(0.5, seed: x + z), K.toon(0xB7B2A8), at: SIMD3(x, T.height(x, z) + 0.08 * s, z), scale: SIMD3(s, s * 0.6, s * 0.85))
    }

    private func cloud(_ b: IslandMeshBuilder, _ x: Float, _ y: Float, _ z: Float, _ s: Float) {
        let base = S.translation(x, y, z) * S.scale(s, s, s)
        for (a, bb, c, r) in [(Float(0), Float(0), Float(0), Float(1)), (1.1, -0.2, 0.2, 0.75), (-1.1, -0.25, 0, 0.7), (0.4, 0.45, -0.2, 0.7)] {
            b.add(S.sphere(r, 16, 10), K.unlit(0xFFFFFF), at: SIMD3(a, bb, c), parent: base)
        }
    }

    // MARK: sky

    private static func makeSkyDome() -> ModelEntity {
        var g = S.sphere(300, 24, 16)
        var flipped: [UInt32] = []
        var i = 0
        while i + 2 < g.indices.count { flipped.append(contentsOf: [g.indices[i], g.indices[i + 2], g.indices[i + 1]]); i += 3 }
        g.indices = flipped
        g.normals = g.normals.map { -$0 }
        // Register before the material is built, or the dome renders untextured white.
        IslandTextures.register("sky") { skyImage(IslandSky.palette(elevation: 45)) }
        let b = IslandMeshBuilder()
        b.add(g, K.unlitTexture("sky"))
        return b.build(name: "sky") ?? ModelEntity()
    }

    static func skyImage(_ p: IslandSkyPalette) -> CGImage? {
        IslandTextures.image(width: 4, height: 256) { _, y in
            // v = 1 at the top of the sphere (row 0 of the image).
            let t = Float(y) / 255
            let horizon: Float = 0.5
            if t >= horizon { return IslandColor.hex(p.bottom) }
            let k = t / horizon
            let c = k < 0.6 ? p.top + (p.mid - p.top) * (k / 0.6) : p.mid + (p.bottom - p.mid) * ((k - 0.6) / 0.4)
            return IslandColor.hex(c)
        }
    }

    private func buildNightSky() {
        let b = IslandMeshBuilder()
        var seed: UInt64 = 7
        func rnd() -> Float { seed = (seed &* 16807) % 2147483647; return Float(seed) / 2147483647 }
        let star = S.octahedron(0.9)
        for _ in 0..<260 {
            let a = rnd() * .pi * 2, y = 0.12 + rnd() * 0.88, h = (1 - y * y).squareRoot()
            b.add(star, K.unlit(0xFFF6D8), at: SIMD3(cos(a) * h * 280, y * 280, sin(a) * h * 280))
        }
        b.add(S.sphere(7, 20, 14), K.unlit(0xFFF4D0), at: SIMD3(-120, 150, -170))
        if let e = b.build(name: "stars") { nightOnly.addChild(e) }
    }
}
