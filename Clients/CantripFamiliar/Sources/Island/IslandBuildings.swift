import Foundation
import RealityKit
import simd

/// Group-chat buildings (port of the cottage family in island_cozy.js). Each building is built in
/// its own frame (door toward +z) and turned to face the plaza.
@MainActor
struct IslandBuildingParts {
    let body: Entity
    let dayGlass: Entity
    let nightGlass: Entity
    let nightLight: Entity?
    /// Height above the ground for the name sign.
    let signHeight: Float
}

@MainActor
enum IslandBuildings {
    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey

    private struct Style {
        var w: Float = 2.5, d: Float = 2.1, h: Float = 1.6
        var wall: UInt32 = 0xFFF3DF, roof: UInt32 = 0xE36A5C, pitch: Float = 0.95, door: UInt32 = 0x7A5236
        var chimney = false, round = true
    }

    private static func style(_ kind: IslandVenueKind) -> Style {
        switch kind {
        case .workshop: return Style(w: 3.2, d: 2.5, h: 1.7, wall: 0xD9B48A, roof: 0x5E7FA8, pitch: 0.6, door: 0x5E7FA8)
        case .countingHouse: return Style(w: 2.9, d: 2.3, h: 1.8, wall: 0xFFF8EC, roof: 0x4FB08A, pitch: 0.7, round: false)
        case .postOffice: return Style(w: 2.5, d: 2.1, h: 1.7, wall: 0xFFF0E0, roof: 0xE0564B, door: 0x4C6FA8, chimney: true)
        case .harbor: return Style(w: 2.4, d: 2.0, h: 1.5, wall: 0xEAF4FF, roof: 0x5F8FDB, pitch: 0.8)
        case .bandstand: return Style(w: 2.6, d: 2.2, h: 1.6, wall: 0xFFF1F6, roof: 0xF29BBE, pitch: 0.9)
        case .greenhouse: return Style(w: 2.6, d: 2.1, h: 1.5, wall: 0xF2FFF6, roof: 0x5DB85A, pitch: 0.8, round: false)
        case .kitchen: return Style(w: 2.7, d: 2.2, h: 1.6, wall: 0xFFF3DF, roof: 0xF08A24, door: 0x9C6B45, chimney: true)
        case .gym: return Style(w: 2.9, d: 2.3, h: 1.7, wall: 0xEFF3F8, roof: 0x6A6FD8, pitch: 0.7, round: false)
        case .clubhouse: return Style(w: 2.6, d: 2.2, h: 1.6, wall: 0xFFF3DF, roof: 0xA06CD5, chimney: true)
        }
    }

    /// A finished building for a group chat.
    static func building(_ kind: IslandVenueKind, name: String, december: Bool) -> IslandBuildingParts {
        let st = style(kind)
        let b = IslandMeshBuilder(), day = IslandMeshBuilder(), night = IslandMeshBuilder()
        cottage(st, b, day, night, december: december)
        extras(kind, st, b)
        let body = b.build(name: "venue-\(name)") ?? ModelEntity()
        let light = PointLight()
        light.light.color = .init(islandHex: 0xFFC870)
        light.light.intensity = 5000
        light.light.attenuationRadius = 5
        light.position = SIMD3(0, 1.1, st.d / 2 + 0.7)
        return IslandBuildingParts(body: body, dayGlass: day.build(name: "glass-day") ?? Entity(),
                                   nightGlass: night.build(name: "glass-night") ?? Entity(), nightLight: light,
                                   signHeight: 0.2 + st.h + st.pitch + 0.55)
    }

    /// A group chat that has not had enough messages yet: half-built walls, scaffolding, crane.
    static func site() -> IslandBuildingParts {
        let st = Style(w: 2.6, d: 2.2, h: 1.8, wall: 0xFFF0DA)
        let b = IslandMeshBuilder()
        let wood = K.toon(0xE0B47A), pole = K.toon(0xC9CED6), yellow = K.toon(0xF4C430)
        b.add(S.roundedBox(st.w + 0.3, 0.2, st.d + 0.3, 0.06), K.toon(0xD9CDBB), at: SIMD3(0, 0.1, 0))
        b.add(S.roundedBox(st.w, st.h * 0.4, st.d, 0.05), K.toon(st.wall), at: SIMD3(0, 0.2 + st.h * 0.2, 0))
        for sx: Float in [-1, 1] { for sz: Float in [-1, 1] { b.add(S.roundedBox(0.12, 2.0, 0.12, 0.02), wood, at: SIMD3(sx * 1.25, 1.2, sz * 1.05)) } }
        for sz: Float in [-1, 1] { b.add(S.roundedBox(2.62, 0.12, 0.12, 0.02), wood, at: SIMD3(0, 2.2, sz * 1.05)) }
        for sx: Float in [-1, 1] { b.add(S.roundedBox(0.12, 0.12, 2.22, 0.02), wood, at: SIMD3(sx * 1.25, 2.2, 0)) }
        for i in 0..<4 { b.add(S.cylinder(0.03, 0.03, 2.4, 6), pole, at: SIMD3(-1.1 + Float(i) * 0.73, 1.2, 1.55)) }
        for y: Float in [1.0, 1.8] { b.add(S.roundedBox(2.4, 0.05, 0.32, 0.02), wood, at: SIMD3(0, y, 1.55)) }
        let crane = S.translation(-2.0, 0, -1.3)
        b.add(S.roundedBox(0.26, 4.2, 0.26, 0.04), yellow, at: SIMD3(0, 2.1, 0), parent: crane)
        b.add(S.roundedBox(3.4, 0.18, 0.2, 0.04), yellow, at: SIMD3(1.1, 4.2, 0), parent: crane)
        b.add(S.roundedBox(0.55, 0.42, 0.38, 0.05), K.toon(0x8C8F96), at: SIMD3(-0.55, 3.95, 0), parent: crane)
        b.add(S.cylinder(0.01, 0.01, 1.8, 4), K.toon(0x333333), at: SIMD3(2.3, 3.3, 0), parent: crane)
        b.add(S.roundedBox(0.85, 0.12, 0.3, 0.03), wood, at: SIMD3(2.3, 2.35, 0), parent: crane)
        for i in 0..<4 { b.add(S.roundedBox(1.5, 0.08, 0.22, 0.02), wood, at: SIMD3(1.9, 0.08 + Float(i) * 0.09, 1.35)) }
        return IslandBuildingParts(body: b.build(name: "site") ?? ModelEntity(), dayGlass: Entity(), nightGlass: Entity(),
                                   nightLight: nil, signHeight: 4.6)
    }

    /// An open lot waiting for the next group chat.
    static func plot() -> IslandBuildingParts {
        let b = IslandMeshBuilder()
        b.add(S.roundedBox(2.6, 0.06, 2.2, 0.02), K.toon(0xB98B5E), at: SIMD3(0, 0.03, 0))
        for i in 0..<6 { b.add(S.roundedBox(2.4, 0.05, 0.14, 0.02), K.toon(0xA67A50), at: SIMD3(0, 0.07, -0.9 + Float(i) * 0.36)) }
        for sx: Float in [-1, 1] { for sz: Float in [-1, 1] { b.add(S.roundedBox(0.07, 0.45, 0.07, 0.02), K.toon(0xF4EBDD), at: SIMD3(sx * 1.3, 0.22, sz * 1.1)) } }
        return IslandBuildingParts(body: b.build(name: "plot") ?? ModelEntity(), dayGlass: Entity(), nightGlass: Entity(),
                                   nightLight: nil, signHeight: 1.1)
    }

    // MARK: cottage

    private static func cottage(_ st: Style, _ b: IslandMeshBuilder, _ day: IslandMeshBuilder, _ night: IslandMeshBuilder, december: Bool) {
        let w = st.w, d = st.d, h = st.h, top = 0.2 + h
        b.add(S.roundedBox(w + 0.3, 0.2, d + 0.3, 0.06), K.toon(0xD9CDBB), at: SIMD3(0, 0.1, 0))
        b.add(S.roundedBox(w, h, d, 0.08), K.toon(st.wall), at: SIMD3(0, 0.2 + h / 2, 0))
        b.add(S.gable(width: w - 0.04, pitch: st.pitch, depth: d - 0.06), K.toon(st.wall), at: SIMD3(0, top - 0.02, 0))
        let th = atan2(st.pitch, w / 2), len = (w / 2 + 0.35) / cos(th)
        let roof = K.toon(st.roof)
        for s: Float in [-1, 1] {
            b.add(S.roundedBox(len, 0.2, d + 0.55, 0.08), roof,
                  at: SIMD3(s * (len / 2) * cos(th), top + st.pitch - (len / 2) * sin(th) + 0.1, 0), rotation: S.rotationZ(-s * th))
        }
        b.add(S.cylinder(0.11, 0.11, d + 0.6, 12), K.toon(IslandColor.scaled(st.roof, 0.82)),
              at: SIMD3(0, top + st.pitch + 0.16, 0), rotation: S.rotationX(.pi / 2))
        // Door with a rounded top, knob and step.
        b.add(S.roundedBox(0.6, 0.95, 0.1, 0.04), K.toon(st.door), at: SIMD3(0, 0.675, d / 2 + 0.03))
        b.add(S.cylinder(0.3, 0.3, 0.1, 20), K.toon(st.door), at: SIMD3(0, 1.15, d / 2 + 0.03), rotation: S.rotationX(.pi / 2))
        b.add(S.sphere(0.035, 8, 6), K.toon(0xF2C94C), at: SIMD3(0.19, 0.7, d / 2 + 0.1))
        b.add(S.roundedBox(0.9, 0.08, 0.4, 0.03), K.toon(0xD9CDBB), at: SIMD3(0, 0.24, d / 2 + 0.25))
        // Windows: frame + flower box on the body, glass in the day/night sets (lit after dusk).
        func window(_ p: SIMD3<Float>, _ ry: Float) {
            let f = S.translation(p.x, p.y, p.z) * S.rotationY(ry)
            if st.round {
                b.add(S.torus(0.24, 0.045, 8, 24), K.toon(0xFFFFFF), at: SIMD3(0, 0, 0.02), parent: f)
                day.add(S.disc(0.24, 24), K.unlit(0xCFE6F2), at: SIMD3(0, 0, 0.01), rotation: S.rotationX(.pi / 2), parent: f)
                night.add(S.disc(0.24, 24), K.unlit(0xFFD27A), at: SIMD3(0, 0, 0.01), rotation: S.rotationX(.pi / 2), parent: f)
            } else {
                b.add(S.roundedBox(0.56, 0.56, 0.06, 0.03), K.toon(0xFFFFFF), at: .zero, parent: f)
                day.add(S.box(0.46, 0.46, 0.01), K.unlit(0xCFE6F2), at: SIMD3(0, 0, 0.035), parent: f)
                night.add(S.box(0.46, 0.46, 0.01), K.unlit(0xFFD27A), at: SIMD3(0, 0, 0.035), parent: f)
            }
            b.add(S.box(0.04, 0.46, 0.03), K.toon(0xFFFFFF), at: SIMD3(0, 0, 0.05), parent: f)
            b.add(S.box(0.46, 0.04, 0.03), K.toon(0xFFFFFF), at: SIMD3(0, 0, 0.05), parent: f)
            b.add(S.roundedBox(0.62, 0.14, 0.18, 0.03), K.toon(0x9C6B45), at: SIMD3(0, -0.36, 0.1), parent: f)
            let blooms: [UInt32] = [0xFF8FB8, 0xFFE066, 0xFF7A5C]
            for i in 0..<5 { b.add(S.sphere(0.055, 8, 6), K.toon(blooms[i % 3]), at: SIMD3(-0.22 + Float(i) * 0.11, -0.27, 0.12), parent: f) }
        }
        if w > 2.1 { for s: Float in [-1, 1] { window(SIMD3(s * (w / 2 - 0.55), 0.2 + h * 0.6, d / 2 + 0.02), 0) } }
        for s: Float in [-1, 1] { window(SIMD3(s * (w / 2 + 0.02), 0.2 + h * 0.6, 0), s * .pi / 2) }
        if st.chimney { b.add(S.roundedBox(0.34, 0.8, 0.34, 0.05), K.toon(0xC97B5E), at: SIMD3(w * 0.22, top + st.pitch * 0.62, -d * 0.2)) }
        if december { b.add(S.torus(0.16, 0.06, 8, 20), K.toon(0x2E7D4A), at: SIMD3(0, 0.98, d / 2 + 0.1)) }
        for s: Float in [-0.55, 0.55] {
            b.add(S.cylinder(0.13, 0.1, 0.22, 12), K.toon(0xC9734A), at: SIMD3(s, 0.31, d / 2 + 0.3))
            b.add(S.blob(0.17, seed: s), K.toon(0x4FA94E), at: SIMD3(s, 0.55, d / 2 + 0.3))
        }
    }

    private static func extras(_ kind: IslandVenueKind, _ st: Style, _ b: IslandMeshBuilder) {
        switch kind {
        case .countingHouse:
            for i in 0..<4 { b.add(S.cylinder(0.1, 0.12, 1.75, 14), K.toon(0xFFFFFF), at: SIMD3(-1.05 + Float(i) * 0.7, 1.08, 1.5)) }
            b.add(S.roundedBox(3.1, 0.16, 0.85, 0.04), K.toon(0xFFFFFF), at: SIMD3(0, 2.03, 1.42))
            b.add(S.cylinder(0.22, 0.22, 0.06, 24), K.toon(0xF2C94C), at: SIMD3(0, 2.35, 1.86), rotation: S.rotationX(.pi / 2))
        case .workshop:
            b.add(S.roundedBox(1.4, 1.2, 0.1, 0.04), K.toon(0x8FA3B8), at: SIMD3(-0.75, 0.8, st.d / 2 + 0.04))
            for i in 0..<4 { b.add(S.box(1.36, 0.03, 0.11), K.toon(0x6F8296), at: SIMD3(-0.75, 0.4 + Float(i) * 0.27, st.d / 2 + 0.05)) }
            b.add(S.sphere(0.5, 20, 10, thetaLength: 0.9), K.toon(0xFFFFFF), at: SIMD3(0.9, 2.75, -0.4), rotation: S.rotationX(-0.9))
            for i in 0..<3 { b.add(S.roundedBox(0.45, 0.4, 0.45, 0.04), K.toon(0xC28E58), at: SIMD3(1.85, 0.2 + (i == 2 ? 0.4 : 0), 0.55 - Float(i % 2) * 0.5)) }
        case .postOffice:
            let mb = S.translation(1.55, 0, 1.4)
            b.add(S.cylinder(0.045, 0.045, 0.8, 8), K.toon(0x5B4636), at: SIMD3(0, 0.4, 0), parent: mb)
            b.add(S.roundedBox(0.4, 0.4, 0.55, 0.12), K.toon(0xE0564B), at: SIMD3(0, 0.95, 0), parent: mb)
            b.add(S.box(0.03, 0.2, 0.04), K.toon(0xF2C94C), at: SIMD3(0.22, 1.08, 0), parent: mb)
        case .harbor:
            // Little boat pulled up beside the hut.
            let boat = S.translation(1.9, 0.25, 0.3)
            b.add(S.sphere(1, 20, 10), K.toon(0xFFFFFF), at: .zero, scale: SIMD3(0.45, 0.3, 1.1), parent: boat)
            b.add(S.cylinder(0.03, 0.03, 1.6, 8), K.toon(0x8A5E3C), at: SIMD3(0, 0.9, 0.1), parent: boat)
            b.add(S.roundedBox(0.04, 1.1, 0.8, 0.02), K.toon(0xFFF4E0), at: SIMD3(0, 1.05, -0.25), parent: boat)
        case .bandstand:
            for i in 0..<12 {
                let a = Float(i) / 12 * .pi * 2
                b.add(S.sphere(0.045, 8, 6), K.unlit(0xFFE7A8), at: SIMD3(cos(a) * 1.7, 0.35 + 0.08 * Float(i % 2), sin(a) * 1.4))
            }
            b.add(S.cylinder(0.05, 0.05, 2.6, 8), K.toon(0xFFFFFF), at: SIMD3(1.6, 1.3, 1.2))
            b.add(S.cone(0.3, 0.4, 12), K.toon(0xF29BBE), at: SIMD3(1.6, 2.7, 1.2))
        case .greenhouse:
            b.add(S.roundedBox(1.6, 1.0, 1.2, 0.04), K.clear(0xD8FFF0, 0.35), at: SIMD3(2.1, 0.7, 0))
            for i in 0..<3 {
                b.add(S.cylinder(0.17, 0.13, 0.24, 12), K.toon(0xD9784A), at: SIMD3(1.7 + Float(i) * 0.4, 0.32, 0))
                b.add(S.blob(0.22, seed: Float(i)), K.toon(0x5DB85A), at: SIMD3(1.7 + Float(i) * 0.4, 0.58, 0))
            }
        case .kitchen:
            b.add(S.roundedBox(0.9, 0.5, 0.06, 0.03), K.toon(0xFFFFFF), at: SIMD3(0, 1.85, st.d / 2 + 0.06))
            for i in 0..<4 { b.add(S.box(0.2, 0.5, 0.07), K.toon(0xF08A24), at: SIMD3(-0.3 + Float(i) * 0.2, 1.85, st.d / 2 + 0.07)) }
            b.add(S.cylinder(0.25, 0.3, 0.5, 14), K.toon(0x9C6B45), at: SIMD3(1.75, 0.45, 0.8))
        case .gym:
            b.add(S.cylinder(0.04, 0.04, 1.4, 8), K.toon(0x555555), at: SIMD3(1.95, 0.5, 0.7), rotation: S.rotationZ(.pi / 2))
            for s: Float in [-1, 1] { b.add(S.cylinder(0.25, 0.25, 0.12, 16), K.toon(0x333333), at: SIMD3(1.95 + s * 0.55, 0.5, 0.7), rotation: S.rotationZ(.pi / 2)) }
        case .clubhouse:
            b.add(S.cylinder(0.03, 0.03, 1.4, 6), K.toon(0x8A5E3C), at: SIMD3(-st.w / 2 + 0.2, 3.0, -0.3))
            b.add(S.box(0.5, 0.32, 0.02), K.toon(0xFFD24D), at: SIMD3(-st.w / 2 + 0.47, 3.5, -0.3))
        }
    }
}
