import CoreGraphics
import Foundation
import RealityKit
import simd
import UIKit

/// Pip's Fest theme (port of fest.js): a dance floor with a mirror ball, Pip's main stage where
/// the lighthouse stands in the Village, light towers, bunting and flags. After dusk the neon and
/// lasers come on; in quiet hours the floor and screen turn blue for the silent disco.
@MainActor
enum IslandFest {
    static let neon: [UInt32] = [0xFF4FD8, 0x39F3FF, 0xB6FF3B, 0xFFE24D, 0xFF7A3D, 0x8C6BFF]
    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey
    private typealias T = IslandTerrain

    private static var stageTitle = "Pip"

    // MARK: textures

    private static var registered = false
    static func registerTextures() {
        guard !registered else { return }
        registered = true
        IslandTextures.register("fest-floor-day") { floorImage(.day) }
        IslandTextures.register("fest-floor-party") { floorImage(.party) }
        IslandTextures.register("fest-floor-quiet") { floorImage(.quiet) }
        IslandTextures.register("fest-led") { ledImage(quiet: false) }
        IslandTextures.register("fest-led-quiet") { ledImage(quiet: true) }
        IslandTextures.register("fest-stripes-purple") { stripes(0xA488DA) }
        IslandTextures.register("fest-stripes-orange") { stripes(0xFF7A3D) }
    }

    /// The main stage's screen reads "{PIP}'S FEST"; follows Pip's name.
    static func setStageTitle(_ pip: String) {
        guard pip != stageTitle else { return }
        stageTitle = pip
        guard registered else { return }
        if let img = ledImage(quiet: false) { IslandTextures.update("fest-led", image: img) }
    }

    private enum FloorMode { case day, party, quiet }

    private static func floorImage(_ mode: FloorMode) -> CGImage? {
        IslandTextures.drawn(width: 512, height: 512) { g in
            let n = 12, s = CGFloat(512) / CGFloat(n)
            let party: [UInt32] = [0xFF4FD8, 0x39F3FF, 0xB6FF3B, 0xFFE24D, 0xFF7A3D, 0x8C6BFF]
            let blue: [UInt32] = [0x3B4E9A, 0x2C6C8F, 0x4B3B8F]
            g.setFillColor(UIColor(islandHex: mode == .day ? 0xCFC3DC : 0x151022).cgColor)
            g.fill(CGRect(x: 0, y: 0, width: 512, height: 512))
            for i in 0..<n {
                for j in 0..<n {
                    let h = (i * 37 + j * 53) % 6
                    let color: UInt32
                    switch mode {
                    case .day: color = (i + j) % 2 == 0 ? 0xF3EAF8 : 0xE3D9EE
                    case .party: color = (i + j) % 3 != 0 ? party[h] : 0x221B33
                    case .quiet: color = (i + j) % 2 == 0 ? blue[h % 3] : 0x1A1F3A
                    }
                    g.setFillColor(UIColor(islandHex: color).cgColor)
                    g.fill(CGRect(x: CGFloat(i) * s + 2, y: CGFloat(j) * s + 2, width: s - 4, height: s - 4))
                }
            }
        }
    }

    private static func ledImage(quiet: Bool) -> CGImage? {
        IslandTextures.drawn(width: 1024, height: 512) { g in
            let top = UIColor(islandHex: quiet ? 0x1B2A6B : 0x5B1F8F), bottom = UIColor(islandHex: quiet ? 0x0E1636 : 0x1B0F3A)
            if let grad = CGGradient(colorsSpace: CGColorSpace(name: CGColorSpace.sRGB),
                                     colors: [top.cgColor, bottom.cgColor] as CFArray, locations: [0, 1]) {
                g.drawLinearGradient(grad, start: .zero, end: CGPoint(x: 0, y: 512), options: [])
            }
            UIGraphicsPushContext(g)
            let title = quiet ? "🎧 SILENT DISCO" : "\(stageTitle.uppercased())’S FEST"
            let sub = quiet ? "quiet hours · headphones only" : "main stage · live now"
            func draw(_ text: String, size: CGFloat, weight: UIFont.Weight, y: CGFloat, color: UInt32) {
                var font = UIFont.systemFont(ofSize: size, weight: weight)
                if let d = font.fontDescriptor.withDesign(.rounded) { font = UIFont(descriptor: d, size: size) }
                let attrs: [NSAttributedString.Key: Any] = [.font: font, .foregroundColor: UIColor(islandHex: color)]
                var w = (text as NSString).size(withAttributes: attrs).width
                var f = font
                if w > 940 { f = font.withSize(size * 940 / w); w = 940 }
                let a2: [NSAttributedString.Key: Any] = [.font: f, .foregroundColor: UIColor(islandHex: color)]
                (text as NSString).draw(at: CGPoint(x: (1024 - w) / 2, y: y), withAttributes: a2)
            }
            draw(title, size: 118, weight: .black, y: 150, color: quiet ? 0x9FC3FF : 0xFFE24D)
            draw(sub, size: 54, weight: .bold, y: 320, color: quiet ? 0x6F86FF : 0x39F3FF)
            UIGraphicsPopContext()
        }
    }

    private static func stripes(_ c: UInt32) -> CGImage? {
        IslandTextures.image(width: 256, height: 32) { x, _ in (x / 16) % 2 == 0 ? 0xFFFFFF : c }
    }

    // MARK: scene

    static func build(into world: IslandWorld, december: Bool) {
        registerTextures()
        let b = IslandMeshBuilder(), day = IslandMeshBuilder(), night = IslandMeshBuilder()
        let party = IslandMeshBuilder(), quiet = IslandMeshBuilder()
        danceFloor(world, b, day, night, party, quiet)
        mainStage(world, b, day, night, party, quiet, december: december)
        for (x, z, ry) in [(Float(-4.6), Float(-0.4), Float(1.2)), (4.2, -2.2, -1.2)] { lightTower(world, b, day, night, x, z, ry) }
        bunting(b, [SIMD2(-3.8, 2.8), SIMD2(-1.2, 4.3), SIMD2(1.6, 4.2), SIMD2(4.0, 2.4)], 2.1)
        bunting(b, [SIMD2(-4.4, -3.4), SIMD2(-6.0, -0.4)], 1.9)
        bunting(b, [SIMD2(4.4, -3.2), SIMD2(6.2, 0.2)], 1.9)
        for (x, z, c) in [(Float(-4.2), Float(6.2), UInt32(0xFF4FD8)), (4.6, 6.0, 0x39F3FF), (-5.4, -6.4, 0xB6FF3B),
                          (3.4, -9.4, 0xFFE24D), (11.0, -1.0, 0x8C6BFF), (-11.2, 2.4, 0xFF7A3D)] {
            featherFlag(b, x, z, c)
            world.addObstacle(SIMD2(x, z), 0.3)
        }
        if let e = b.build(name: "fest") { world.addThemed(e) }
        world.addThemedLights(day: day.build(name: "fest-day"), night: night.build(name: "fest-night"))
        if let e = party.build(name: "fest-party") { world.partyOnly.addChild(e) }
        if let e = quiet.build(name: "fest-quiet") { world.quietOnly.addChild(e) }
        world.lasers = lasers(world)
    }

    /// Straight truss beam from a to c.
    private static func beam(_ b: IslandMeshBuilder, _ a: SIMD3<Float>, _ c: SIMD3<Float>, _ r: Float = 0.08,
                             _ mat: IslandMaterialKey = K.toon(0xC9CED6), parent: simd_float4x4 = matrix_identity_float4x4) {
        let d = c - a, len = simd_length(d)
        guard len > 0.001 else { return }
        b.add(S.cylinder(r, r, len, 6), mat, at: (a + c) / 2, rotation: S.orient(d), parent: parent)
    }

    private static func speaker(_ b: IslandMeshBuilder, _ p: SIMD3<Float>, _ w: Float, _ h: Float, parent: simd_float4x4) {
        b.add(S.roundedBox(w, h, 0.7, 0.04), K.toon(0x1E1D26), at: p + SIMD3(0, h / 2, 0), parent: parent)
        for (dy, r) in [(Float(0.15), Float(0.24)), (-0.2, 0.12)] {
            b.add(S.cylinder(r, r * 0.6, 0.06, 20), K.toon(0x3A3946), at: p + SIMD3(0, h / 2 + dy * h * 1.6, 0.34), rotation: S.rotationX(.pi / 2), parent: parent)
            b.add(S.sphere(r * 0.35, 10, 8), K.toon(0x55545F), at: p + SIMD3(0, h / 2 + dy * h * 1.6, 0.37), parent: parent)
        }
    }

    private static func danceFloor(_ world: IslandWorld, _ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder,
                                   _ party: IslandMeshBuilder, _ quiet: IslandMeshBuilder) {
        let y = T.height(0, 0)
        b.add(S.cylinder(3.4, 3.5, 0.24, 64), K.toon(0x2A2733), at: SIMD3(0, y - 0.04, 0))
        day.add(S.disc(3.4, 64), K.texture("fest-floor-day"), at: SIMD3(0, y + 0.081, 0))
        party.add(S.disc(3.4, 64), K.unlitTexture("fest-floor-party"), at: SIMD3(0, y + 0.082, 0))
        quiet.add(S.disc(3.4, 64), K.unlitTexture("fest-floor-quiet"), at: SIMD3(0, y + 0.082, 0))
        for i in 0..<40 {
            let a = Float(i) / 40 * 2 * .pi
            let p = SIMD3(cos(a) * 3.45, y + 0.1, sin(a) * 3.45)
            day.add(S.sphere(0.05, 8, 6), K.unlit(0xF4EBDD), at: p)
            night.add(S.sphere(0.05, 8, 6), K.unlit(neon[i % 6]), at: p)
        }
        // Mirror ball on a truss arch behind the floor.
        let z: Float = -1.6
        for x: Float in [-3.0, 3.0] {
            beam(b, SIMD3(x, y, z), SIMD3(x, y + 4.0, z), 0.09)
            world.addObstacle(SIMD2(x, z), 0.35)
        }
        beam(b, SIMD3(-3.0, y + 4.0, z), SIMD3(3.0, y + 4.0, z), 0.09)
        b.add(S.cylinder(0.01, 0.01, 0.6, 4), K.toon(0x333333), at: SIMD3(0, y + 3.7, z))
        b.add(S.sphere(0.38, 18, 12), K.glossy(0xE8ECF2), at: SIMD3(0, y + 3.2, z))
        party.add(S.sphere(0.4, 18, 12), K.clear(0xBFA8FF, 0.25), at: SIMD3(0, y + 3.2, z))
        let light = PointLight()
        light.light.color = UIColor(islandHex: 0xE2B8FF)
        light.light.intensity = 70000
        light.light.attenuationRadius = 10
        light.position = SIMD3(0, y + 3.0, 0)
        world.partyOnly.addChild(light)
        let calm = PointLight()
        calm.light.color = UIColor(islandHex: 0x6F86FF)
        calm.light.intensity = 30000
        calm.light.attenuationRadius = 8
        calm.position = SIMD3(0, y + 3.0, 0)
        world.quietOnly.addChild(calm)
    }

    /// Stage frame: at the lighthouse site, scaled to leave room for the lot in front of it.
    static var stageFrame: simd_float4x4 {
        let site = IslandWorld.lighthouseSite
        return S.translation(site.x, T.height(site.x, site.y) - 0.02, site.y) * S.rotationY(atan2(-site.x, -site.y)) * S.scale(0.8, 0.8, 0.8)
    }

    private static func mainStage(_ world: IslandWorld, _ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder,
                                  _ party: IslandMeshBuilder, _ quiet: IslandMeshBuilder, december: Bool) {
        let f = stageFrame
        let W: Float = 7.2, D: Float = 3.2, DH: Float = 0.9
        b.add(S.roundedBox(W, DH, D, 0.06), K.toon(0x2A2733), at: SIMD3(0, DH / 2, 0), parent: f)
        b.add(S.roundedBox(W + 0.1, 0.06, D + 0.1, 0.03), K.toon(0x3B3A48), at: SIMD3(0, DH, 0), parent: f)
        for i in 0..<18 {
            let p = SIMD3(-W / 2 + 0.3 + Float(i) * 0.39, DH - 0.18, D / 2 + 0.02)
            day.add(S.box(0.28, 0.06, 0.02), K.unlit(0xD8D4E6), at: p, parent: f)
            night.add(S.box(0.28, 0.06, 0.02), K.unlit(neon[i % 6]), at: p, parent: f)
        }
        // LED wall (always on); the silent-disco screen covers it in quiet hours.
        b.add(S.roundedBox(5.7, 3.0, 0.2, 0.04), K.toon(0x1E1D26), at: SIMD3(0, DH + 1.75, -D / 2 + 0.12), parent: f)
        b.add(S.box(5.4, 2.7, 0.02), K.unlitTexture("fest-led"), at: SIMD3(0, DH + 1.75, -D / 2 + 0.24), parent: f)
        quiet.add(S.box(5.4, 2.7, 0.02), K.unlitTexture("fest-led-quiet"), at: SIMD3(0, DH + 1.75, -D / 2 + 0.27), parent: f)
        // Truss roof.
        let px = W / 2 - 0.15, pz = D / 2 - 0.15
        for sx: Float in [-1, 1] {
            for sz: Float in [-1, 1] { beam(b, SIMD3(sx * px, 0, sz * pz), SIMD3(sx * px, 4.6, sz * pz), 0.1, parent: f) }
            beam(b, SIMD3(sx * px, 4.6, pz), SIMD3(sx * px, 4.6, -pz), 0.1, parent: f)
        }
        for i in 0..<4 {
            let z = pz - Float(i) * (D - 0.3) / 3
            beam(b, SIMD3(-px, 4.6, z), SIMD3(px, 4.6, z), 0.1, parent: f)
        }
        for i in 0..<7 {
            let p = SIMD3(-W / 2 + 0.8 + Float(i) * 0.93, 4.38, D / 2 - 0.2)
            b.add(S.roundedBox(0.28, 0.22, 0.28, 0.04), K.toon(0x2A2733), at: p, parent: f)
            day.add(S.disc(0.08, 12), K.unlit(0xDDDDDD), at: p + SIMD3(0, -0.02, 0.15), rotation: S.rotationX(.pi / 2), parent: f)
            night.add(S.disc(0.08, 12), K.unlit(neon[i % 6]), at: p + SIMD3(0, -0.02, 0.15), rotation: S.rotationX(.pi / 2), parent: f)
        }
        // DJ booth with dino spikes (Pip's).
        let booth = f * S.translation(0, DH + 0.45, 0.35)
        b.add(S.roundedBox(1.9, 0.9, 0.7, 0.05), K.plush(0x6CC765), at: .zero, parent: booth)
        for i in 0..<5 { b.add(S.cone(0.11, 0.2, 4), K.toon(0xFFF3C4), at: SIMD3(-0.72 + Float(i) * 0.36, 0.52, 0), parent: booth) }
        b.add(S.roundedBox(1.7, 0.05, 0.55, 0.02), K.toon(0x222222), at: SIMD3(0, 0.47, -0.02), parent: booth)
        for s: Float in [-1, 1] { b.add(S.cylinder(0.16, 0.16, 0.03, 20), K.toon(0x444444), at: SIMD3(s * 0.5, 0.51, -0.02), parent: booth) }
        for s: Float in [-1, 1] {
            speaker(b, SIMD3(s * (W / 2 + 0.55), 0, 0.6), 1.0, 0.9, parent: f)
            speaker(b, SIMD3(s * (W / 2 + 0.55), 0.9, 0.6), 1.0, 0.9, parent: f)
            speaker(b, SIMD3(s * (W / 2 + 0.55), 1.8, 0.6), 0.9, 0.7, parent: f)
        }
        if december {
            let cols: [UInt32] = [0xD8342C, 0xF2C94C, 0x2E7D4A]
            for i in 0..<9 {
                let p = SIMD3(-W / 2 + 0.6 + Float(i) * 0.75, 4.15 - sin(Float(i) / 8 * .pi) * 0.25, D / 2 - 0.15)
                b.add(S.sphere(0.13, 12, 8), K.toon(cols[i % 3]), at: p, parent: f)
            }
        }
        // Down spots (party).
        for x: Float in [-2.2, 0, 2.2] {
            party.add(S.cone(0.7, 4.4, 20, openEnded: true), K.clear(0xBFA8FF, 0.09), at: SIMD3(x, 2.2, 0.6), parent: f)
        }
        let light = PointLight()
        light.light.color = UIColor(islandHex: 0xC86BFF)
        light.light.intensity = 30000
        light.light.attenuationRadius = 12
        let lp = f * SIMD4<Float>(0, 3, 3, 1)
        light.position = SIMD3(lp.x, lp.y, lp.z)
        world.partyOnly.addChild(light)
        // Walkers go around the deck (two circles cover its width).
        let site = IslandWorld.lighthouseSite, fwd = simd_normalize(-site), side = SIMD2(fwd.y, -fwd.x)
        for s: Float in [-1, 1] { world.addObstacle(site + side * s * 1.6, 1.7) }
    }

    /// Laser fan from the stage roof over the dance floor (party only; turned slowly while drawing).
    private static func lasers(_ world: IslandWorld) -> Entity {
        let pivot = Entity()
        let top = stageFrame * SIMD4<Float>(0, 4.4, 1.4, 1)
        pivot.position = SIMD3(top.x, top.y, top.z)
        let site = IslandWorld.lighthouseSite
        pivot.orientation = simd_quatf(angle: atan2(-site.x, -site.y), axis: SIMD3(0, 1, 0))
        let b = IslandMeshBuilder()
        let cols: [UInt32] = [0x39F3FF, 0xFF4FD8, 0xB6FF3B]
        let len: Float = 20
        for i in 0..<9 {
            let a = (Float(i) / 8 - 0.5) * 1.9
            let dir = simd_normalize(SIMD3(sin(a), 0.32, cos(a)))
            b.add(S.cylinder(0.05, 0.018, len, 6, openEnded: true), K.clear(cols[i % 3], 0.5), at: dir * len / 2, rotation: S.orient(dir))
        }
        if let e = b.build(name: "lasers") { pivot.addChild(e) }
        world.partyOnly.addChild(pivot)
        return pivot
    }

    private static func lightTower(_ world: IslandWorld, _ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder,
                                   _ x: Float, _ z: Float, _ ry: Float) {
        let f = S.translation(x, T.height(x, z), z) * S.rotationY(ry)
        for (dx, dz) in [(Float(-0.18), Float(-0.18)), (0.18, -0.18), (-0.18, 0.18), (0.18, 0.18)] {
            beam(b, SIMD3(dx, 0, dz), SIMD3(dx * 0.6, 3.4, dz * 0.6), 0.04, parent: f)
        }
        for y: Float in [0.8, 1.6, 2.4] { b.add(S.box(0.34, 0.04, 0.34), K.toon(0xC9CED6), at: SIMD3(0, y, 0), parent: f) }
        b.add(S.roundedBox(0.5, 0.3, 0.3, 0.04), K.toon(0x2A2733), at: SIMD3(0, 3.5, 0), parent: f)
        for s: Float in [-1, 1] {
            day.add(S.disc(0.1, 12), K.unlit(0xCCCCCC), at: SIMD3(s * 0.12, 3.5, 0.16), rotation: S.rotationX(.pi / 2), parent: f)
            night.add(S.disc(0.1, 12), K.unlit(0xFFFFFF), at: SIMD3(s * 0.12, 3.5, 0.16), rotation: S.rotationX(.pi / 2), parent: f)
        }
        world.addObstacle(SIMD2(x, z), 0.45)
    }

    private static func bunting(_ b: IslandMeshBuilder, _ pts: [SIMD2<Float>], _ height: Float) {
        let cols: [UInt32] = [0xFF8FB8, 0xFFE066, 0x8FD0FF, 0xB6FF3B, 0xC59BFF]
        for (k, p) in pts.enumerated() {
            let y = T.height(p.x, p.y)
            b.add(S.cylinder(0.035, 0.035, height + 0.1, 6), K.toon(0xF4EBDD), at: SIMD3(p.x, y + (height + 0.1) / 2, p.y))
            guard k + 1 < pts.count else { continue }
            let q = pts[k + 1], yq = T.height(q.x, q.y)
            let a = SIMD3(p.x, y + height, p.y), c = SIMD3(q.x, yq + height, q.y)
            beam(b, a, c, 0.008, K.toon(0x555555))
            let n = max(4, Int(simd_distance(p, q) / 0.35))
            for i in 1..<n {
                let t = Float(i) / Float(n)
                let pos = a + (c - a) * t - SIMD3(0, sin(t * .pi) * 0.18 + 0.1, 0)
                let dir = simd_normalize(SIMD2(q.x - p.x, q.y - p.y))
                b.add(S.cone(0.1, 0.2, 3), K.toon(cols[(i + k) % cols.count]), at: pos,
                      rotation: S.rotationY(atan2(dir.x, dir.y)) * S.rotationX(.pi), scale: SIMD3(1, 1, 0.2))
            }
        }
    }

    private static func featherFlag(_ b: IslandMeshBuilder, _ x: Float, _ z: Float, _ c: UInt32) {
        let f = S.translation(x, T.height(x, z), z)
        b.add(S.cylinder(0.03, 0.03, 2.6, 6), K.toon(0x888888), at: SIMD3(0, 1.3, 0), parent: f)
        b.add(S.roundedBox(0.04, 1.6, 0.55, 0.02), K.toon(c), at: SIMD3(0, 1.7, 0.3), parent: f)
    }
}

// MARK: - Fest buildings

/// Festival versions of the group-chat buildings: same lots, same rooms, festival art.
@MainActor
enum IslandFestBuildings {
    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey

    static func building(_ kind: IslandVenueKind) -> IslandBuildingParts {
        IslandFest.registerTextures()
        let b = IslandMeshBuilder(), day = IslandMeshBuilder(), night = IslandMeshBuilder()
        var glow: UInt32 = 0xFF4FD8
        let sign: Float
        switch kind {
        case .workshop: sign = bunker(b, day, night)
        case .countingHouse: sign = tokenBooth(b, day, night); glow = 0xFFE7A8
        case .postOffice: sign = tent(b, day, night, stripes: "fest-stripes-purple", flag: 0xFF4FD8)
        case .gym:
            sign = tent(b, day, night, stripes: "fest-stripes-orange", flag: 0x39F3FF)
            for s: Float in [-1, 1] { dumbbell(b, SIMD3(s * 1.7, 0.12, 0.9)) }
            glow = 0xFFB070
        case .harbor: sign = camp(b, day, night); glow = 0xFFC870
        case .bandstand: sign = dome(b, day, night)
        case .greenhouse: sign = garden(b, day, night); glow = 0x39F3FF
        case .kitchen: sign = trucks(b, day, night); glow = 0xFFE7A8
        case .clubhouse: sign = sideStage(b, day, night); glow = 0x8C6BFF
        }
        let light = PointLight()
        light.light.color = UIColor(islandHex: glow)
        light.light.intensity = 9000
        light.light.attenuationRadius = 6
        light.position = SIMD3(0, 1.0, 1.6)
        return IslandBuildingParts(body: b.build(name: "fest-\(kind.rawValue)") ?? ModelEntity(),
                                   dayGlass: day.build(name: "fest-day") ?? Entity(),
                                   nightGlass: night.build(name: "fest-night") ?? Entity(),
                                   nightLight: light, signHeight: sign)
    }

    private static func neonStrip(_ day: IslandMeshBuilder, _ night: IslandMeshBuilder, _ size: SIMD3<Float>, _ p: SIMD3<Float>,
                                  dayColor: UInt32 = 0xD8D4E6, nightColor: UInt32) {
        day.add(S.box(size.x, size.y, size.z), K.unlit(dayColor), at: p)
        night.add(S.box(size.x, size.y, size.z), K.unlit(nightColor), at: p)
    }

    private static func smallSpeaker(_ b: IslandMeshBuilder, _ x: Float, _ z: Float) {
        b.add(S.roundedBox(0.7, 0.7, 0.6, 0.04), K.toon(0x1E1D26), at: SIMD3(x, 0.35, z))
        b.add(S.cylinder(0.2, 0.12, 0.05, 18), K.toon(0x3A3946), at: SIMD3(x, 0.42, z + 0.3), rotation: S.rotationX(.pi / 2))
    }

    private static func bunker(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        let w: Float = 3.2, d: Float = 2.6, h: Float = 1.8
        b.add(S.roundedBox(w, h, d, 0.05), K.toon(0x8E959E), at: SIMD3(0, h / 2, 0))
        b.add(S.cylinder(d / 2 + 0.1, d / 2 + 0.1, w + 0.2, 24), K.toon(0x6C737C), at: SIMD3(0, h, 0),
              rotation: S.rotationZ(.pi / 2), scale: SIMD3(0.45, 1, 1))
        day.add(S.box(1.6, 1.3, 0.02), K.unlit(0x2A2733), at: SIMD3(0, 0.68, d / 2 + 0.01))
        night.add(S.box(1.6, 1.3, 0.02), K.unlit(0xFF4FD8), at: SIMD3(0, 0.68, d / 2 + 0.01))
        neonStrip(day, night, SIMD3(w - 0.1, 0.05, 0.05), SIMD3(0, h - 0.06, d / 2 + 0.03), dayColor: 0x7FD9E6, nightColor: 0x39F3FF)
        for s: Float in [-1, 1] {
            neonStrip(day, night, SIMD3(0.05, h - 0.1, 0.05), SIMD3(s * (w / 2 - 0.05), h / 2, d / 2 + 0.03), dayColor: 0x7FD9E6, nightColor: 0x39F3FF)
            smallSpeaker(b, s * 1.25, d / 2 + 0.5)
        }
        return 3.0
    }

    private static func tokenBooth(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        b.add(S.roundedBox(2.0, 1.4, 1.4, 0.05), K.toon(0xFFF3DC), at: SIMD3(0, 0.7, 0))
        day.add(S.box(1.2, 0.55, 0.02), K.unlit(0x9FD4E8), at: SIMD3(0, 0.95, 0.71))
        night.add(S.box(1.2, 0.55, 0.02), K.unlit(0xFFE7A8), at: SIMD3(0, 0.95, 0.71))
        b.add(S.roundedBox(1.5, 0.08, 0.35, 0.02), K.toon(0x8A5E3C), at: SIMD3(0, 0.62, 0.85))
        for i in 0..<8 {
            b.add(S.box(0.275, 0.04, 0.7), K.toon(i % 2 == 0 ? 0x55B08F : 0xFFFFFF), at: SIMD3(-0.96 + Float(i) * 0.275, 1.5, 0.95),
                  rotation: S.rotationX(0.5))
        }
        b.add(S.cylinder(0.3, 0.3, 0.08, 24), K.toon(0xF2C94C), at: SIMD3(0, 2.1, 0.2), rotation: S.rotationX(.pi / 2))
        b.add(S.cylinder(0.03, 0.03, 0.6, 6), K.toon(0x888888), at: SIMD3(0, 1.7, 0.2))
        return 2.8
    }

    private static func tent(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder,
                             stripes: String, flag: UInt32) -> Float {
        b.add(S.cylinder(1.4, 1.4, 1.3, 16, openEnded: true), K.texture(stripes), at: SIMD3(0, 0.65, 0))
        b.add(S.cone(1.6, 1.3, 16), K.texture(stripes), at: SIMD3(0, 1.95, 0))
        b.add(S.cylinder(0.03, 0.03, 0.6, 6), K.toon(0x888888), at: SIMD3(0, 2.85, 0))
        b.add(S.roundedBox(0.45, 0.28, 0.03, 0.01), K.toon(flag), at: SIMD3(0.24, 3.0, 0))
        day.add(S.box(0.9, 1.0, 0.02), K.unlit(0x6B4A2F), at: SIMD3(0, 0.5, 1.41))
        night.add(S.box(0.9, 1.0, 0.02), K.unlit(0xFFE7A8), at: SIMD3(0, 0.5, 1.41))
        return 3.4
    }

    private static func dumbbell(_ b: IslandMeshBuilder, _ p: SIMD3<Float>) {
        b.add(S.cylinder(0.03, 0.03, 0.6, 8), K.toon(0x888888), at: p, rotation: S.rotationZ(.pi / 2))
        for s: Float in [-1, 1] { b.add(S.cylinder(0.12, 0.12, 0.08, 14), K.toon(0x2A2733), at: p + SIMD3(s * 0.26, 0, 0), rotation: S.rotationZ(.pi / 2)) }
    }

    private static func camp(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        let cols: [UInt32] = [0x8FB2EC, 0xF2C94C, 0xFF8FB8, 0x7CC45E]
        for (i, t) in [(Float(-1.0), Float(-0.5), Float(0.4)), (0.6, -0.9, -0.3), (1.1, 0.5, 0.9), (-0.5, 0.8, -0.8)].enumerated() {
            b.add(S.cone(0.8, 1.1, 4), K.plush(cols[i]), at: SIMD3(t.0, 0.55, t.1), rotation: S.rotationY(t.2 + .pi / 4), scale: SIMD3(1, 1, 1.4))
            day.add(S.sphere(0.06, 8, 6), K.unlit(0xEDE6D6), at: SIMD3(t.0 + 0.5, 0.12, t.1 + 0.5))
            night.add(S.sphere(0.06, 8, 6), K.unlit(0xFFC870), at: SIMD3(t.0 + 0.5, 0.12, t.1 + 0.5))
        }
        b.add(S.cylinder(0.35, 0.4, 0.15, 12), K.toon(0x8A8A8A), at: SIMD3(0, 0.08, 0.1))
        return 2.2
    }

    private static func dome(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        let r: Float = 1.9
        b.add(S.cylinder(r, r, 0.2, 32), K.toon(0x2A2733), at: SIMD3(0, 0.1, 0))
        let arc = (0...12).map { i -> SIMD2<Float> in let a = Float(i) / 12 * .pi / 2; return SIMD2(cos(a) * r, sin(a) * r) }
        b.add(S.lathe(arc, 32), K.clear(0xE6F2FF, 0.45), at: SIMD3(0, 0.2, 0))
        let strut = K.toon(0xEDEDF2)
        for k in 0..<8 {
            let a = Float(k) / 8 * 2 * .pi
            let pts = (0...10).map { i -> SIMD3<Float> in let t = Float(i) / 10 * .pi / 2; return SIMD3(cos(a) * cos(t) * r, 0.2 + sin(t) * r, sin(a) * cos(t) * r) }
            b.add(S.tube(pts, radius: 0.035, segments: 10, radial: 6), strut, at: .zero)
        }
        for t: Float in [0.35, 0.8, 1.2] {
            let rr = cos(t) * r
            b.add(S.torus(rr, 0.03, 6, 40), strut, at: SIMD3(0, 0.2 + sin(t) * r, 0))
        }
        for i in 0..<12 {
            let a = Float(i) / 12 * 2 * .pi
            let p = SIMD3(cos(a) * r * 0.98, 0.3, sin(a) * r * 0.98)
            day.add(S.sphere(0.06, 8, 6), K.unlit(0xDDDDDD), at: p)
            night.add(S.sphere(0.06, 8, 6), K.unlit(IslandFest.neon[i % 6]), at: p)
        }
        b.add(S.sphere(0.26, 16, 12), K.glossy(0xDDE3EA), at: SIMD3(0, 1.5, 0))
        b.add(S.roundedBox(1.2, 0.7, 0.5, 0.04), K.plush(0xEE93B8), at: SIMD3(0, 0.55, -0.8))
        return 2.7
    }

    private static func garden(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        b.add(S.cylinder(1.9, 2.0, 0.1, 32), K.toon(0x9CCB76), at: SIMD3(0, 0.05, 0))
        for (x, z, s, c) in [(Float(-0.9), Float(-0.4), Float(0.9), UInt32(0xFF8FD0)), (0.8, -0.7, 1.2, 0x39F3FF), (0.2, 0.8, 0.7, 0xB6FF3B), (-1.2, 0.8, 0.55, 0xFFE24D)] {
            b.add(S.cylinder(0.09 * s, 0.13 * s, 0.9 * s, 10), K.toon(0xF4EBDD), at: SIMD3(x, 0.45 * s, z))
            let cap = (0...8).map { i -> SIMD2<Float> in let a = Float(i) / 8 * .pi / 2; return SIMD2(cos(a) * 0.5 * s, sin(a) * 0.35 * s) }
            day.add(S.lathe(cap, 20), K.toon(c), at: SIMD3(x, 0.85 * s, z))
            night.add(S.lathe(cap, 20), K.unlit(c), at: SIMD3(x, 0.85 * s, z))
            for k in 0..<4 { b.add(S.sphere(0.05 * s, 6, 5), K.toon(0xFFFFFF), at: SIMD3(x + cos(Float(k) * 1.6) * 0.28 * s, 0.85 * s + 0.24 * s, z + sin(Float(k) * 1.6) * 0.28 * s)) }
        }
        for (x, z, c) in [(Float(-0.2), Float(-1.3), UInt32(0xEE93B8)), (1.2, 0.6, 0x8FB2EC), (-1.5, 0.1, 0xF2C375)] {
            b.add(S.sphere(0.32, 16, 12), K.plush(c), at: SIMD3(x, 0.2, z), scale: SIMD3(1, 0.6, 1))
        }
        return 2.3
    }

    private static func truck(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder, _ f: simd_float4x4, _ col: UInt32) {
        b.add(S.roundedBox(2.0, 1.2, 1.0, 0.08), K.toon(col), at: SIMD3(0, 0.75, 0), parent: f)
        b.add(S.roundedBox(0.7, 0.9, 0.95, 0.08), K.toon(col), at: SIMD3(1.25, 0.6, 0), parent: f)
        b.add(S.box(0.5, 0.35, 0.02), K.unlit(0x9FD4E8), at: SIMD3(1.45, 0.85, 0.48), parent: f)
        day.add(S.box(1.3, 0.55, 0.02), K.unlit(0xFFF6E6), at: SIMD3(-0.1, 0.85, 0.51), parent: f)
        night.add(S.box(1.3, 0.55, 0.02), K.unlit(0xFFE7A8), at: SIMD3(-0.1, 0.85, 0.51), parent: f)
        b.add(S.box(1.4, 0.3, 0.02), K.toon(0xC2563E), at: SIMD3(-0.1, 1.5, 0.51), parent: f)
        for x: Float in [-0.6, 1.2] {
            for z: Float in [-0.5, 0.5] { b.add(S.cylinder(0.2, 0.2, 0.12, 14), K.toon(0x222222), at: SIMD3(x, 0.2, z), rotation: S.rotationX(.pi / 2), parent: f) }
        }
    }

    private static func trucks(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        truck(b, day, night, S.translation(-0.9, 0, 0.2) * S.rotationY(0.2), 0xF2C375)
        truck(b, day, night, S.translation(1.0, 0, -0.8) * S.rotationY(-0.3), 0x7FC8E8)
        return 2.2
    }

    private static func sideStage(_ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder) -> Float {
        b.add(S.roundedBox(3.0, 0.6, 2.0, 0.05), K.toon(0x2A2733), at: SIMD3(0, 0.3, 0))
        b.add(S.roundedBox(2.6, 1.6, 0.15, 0.04), K.toon(0x1E1D26), at: SIMD3(0, 1.4, -0.85))
        day.add(S.box(2.3, 1.3, 0.02), K.unlit(0x4B3B7A), at: SIMD3(0, 1.4, -0.77))
        night.add(S.box(2.3, 1.3, 0.02), K.unlit(0x8C6BFF), at: SIMD3(0, 1.4, -0.77))
        for i in 0..<8 {
            neonStrip(day, night, SIMD3(0.26, 0.05, 0.02), SIMD3(-1.3 + Float(i) * 0.37, 0.45, 1.01), nightColor: IslandFest.neon[i % 6])
        }
        for sx: Float in [-1.35, 1.35] {
            b.add(S.cylinder(0.06, 0.06, 2.6, 6), K.toon(0xC9CED6), at: SIMD3(sx, 1.3, 0.85))
        }
        b.add(S.cylinder(0.06, 0.06, 2.7, 6), K.toon(0xC9CED6), at: SIMD3(0, 2.6, 0.85), rotation: S.rotationZ(.pi / 2))
        for s: Float in [-1, 1] { smallSpeaker(b, s * 1.9, 0.6) }
        return 3.1
    }
}
