import Foundation
import RealityKit
import simd

/// Inside a group chat's building (port of room.js): the members sit around a table, Pip stands
/// by, and a round window shows the real sky. Static unless someone is talking.
@MainActor
final class IslandRoomInterior {
    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey

    let root = Entity()
    let kind: IslandVenueKind
    private let stools = Entity()
    private var seated: [(resident: IslandResident, rig: IslandVillagerRig, seat: SIMD2<Float>)] = []
    private var talking: [String: TimeInterval] = [:]

    /// Seats around the table (centre 0.1, 0.05), front-most last so faces read from the camera.
    private static let seats: [SIMD2<Float>] = [
        SIMD2(-0.55, -0.75), SIMD2(0.95, -0.6), SIMD2(-0.95, 0.55), SIMD2(0.25, -1.1), SIMD2(1.25, 0.35), SIMD2(-1.2, -0.15),
        SIMD2(-0.35, 1.05), SIMD2(1.0, 1.0),
    ]
    static let pipSpot = SIMD2<Float>(0.6, 1.45)
    static let tableCentre = SIMD2<Float>(0.1, 0.05)
    static let tableY: Float = 0.62

    init(kind: IslandVenueKind) {
        self.kind = kind
        root.addChild(stools)
        buildShell()
        buildFurniture()
    }

    // MARK: members

    func setMembers(_ members: [IslandResident]) {
        guard members.map(\.id) != seated.map(\.resident.id) || members.map(\.look) != seated.map(\.resident.look) else { return }
        for s in seated { s.rig.root.removeFromParent() }
        for child in Array(stools.children) { child.removeFromParent() }
        seated = []
        var seatIndex = 0
        for r in members {
            let rig = IslandVillagerRig(look: r.look, scale: r.isPip ? 1.1 : 1.0)
            let spot: SIMD2<Float>
            if r.isPip {
                spot = Self.pipSpot
                rig.root.position = SIMD3(spot.x, 0.02, spot.y)
                rig.root.orientation = simd_quatf(angle: 0.15, axis: SIMD3(0, 1, 0))
                rig.pose(arms: (SIMD2(18, 10), SIMD2(150, 10)), legs: (0, 0))
            } else {
                guard seatIndex < Self.seats.count else { continue }
                spot = Self.seats[seatIndex]
                seatIndex += 1
                stool(at: spot)
                rig.root.position = SIMD3(spot.x, 0.35, spot.y)
                let toTable = Self.tableCentre - spot
                rig.root.orientation = simd_quatf(angle: atan2(toTable.x, toTable.y), axis: SIMD3(0, 1, 0))
                rig.pose(arms: rig.restArm, legs: (80, 76))
            }
            root.addChild(rig.root)
            seated.append((r, rig, spot))
        }
    }

    /// Someone just posted in the chat: they gesture while "talking" for a couple of seconds.
    func talk(_ residentID: String, now: TimeInterval) { talking[residentID] = now + 2.4 }

    var isAnimating: Bool { !talking.isEmpty }

    func step(clock: TimeInterval) {
        for (id, until) in talking {
            guard let s = seated.first(where: { $0.resident.id == id }) else { talking[id] = nil; continue }
            let legs: (Float, Float) = s.resident.isPip ? (0, 0) : (80, 76)
            if clock >= until {
                talking[id] = nil
                s.rig.pose(arms: s.resident.isPip ? (SIMD2(18, 10), SIMD2(150, 10)) : s.rig.restArm, legs: legs)
                s.rig.head.orientation = simd_quatf(angle: 0, axis: SIMD3(0, 1, 0))
            } else {
                let t = Float(clock)
                s.rig.pose(arms: (SIMD2(20, 10 + 25 * sin(t * 7)), SIMD2(55 + 20 * sin(t * 5), 30)), legs: legs, bob: abs(sin(t * 6)) * 0.01)
                s.rig.head.orientation = simd_quatf(angle: sin(t * 6) * 0.08, axis: SIMD3(1, 0, 0))
            }
        }
    }

    /// Points above each member's head (room-local), for name tags.
    var headAnchors: [(resident: IslandResident, point: SIMD3<Float>)] {
        seated.map { s in
            let base: Float = s.resident.isPip ? 0.02 : 0.35
            return (s.resident, SIMD3(s.seat.x, base + 1.05 * s.rig.scale + 0.12, s.seat.y))
        }
    }

    // MARK: room

    private func buildShell() {
        let b = IslandMeshBuilder()
        b.add(S.box(6.4, 0.1, 5.4), K.toon(0xC7925E), at: SIMD3(0, -0.05, 0))
        for i in 0..<9 { b.add(S.box(0.02, 0.005, 5.4), K.toon(0xA9744A), at: SIMD3(-3.0 + Float(i) * 0.72, 0.002, 0)) }
        b.add(S.box(6.4, 3.4, 0.1), K.toon(wallColor), at: SIMD3(0, 1.7, -2.55))
        b.add(S.box(6.4, 1.0, 0.06), K.toon(0x9C6B45), at: SIMD3(0, 0.5, -2.48))
        b.add(S.roundedBox(6.4, 0.08, 0.14, 0.02), K.toon(0xF4EBDD), at: SIMD3(0, 1.02, -2.46))
        b.add(S.box(0.1, 3.4, 5.4), K.toon(0xB98457), at: SIMD3(-3.05, 1.7, 0))
        b.add(S.roundedBox(0.14, 0.08, 5.4, 0.02), K.toon(0xF4EBDD), at: SIMD3(-2.98, 1.02, 0))
        b.add(S.box(6.4, 0.18, 0.2), K.toon(0x7A5236), at: SIMD3(0, 3.3, -2.4))
        for x: Float in [-2.2, -0.6, 1.0, 2.6] { b.add(S.box(0.2, 0.2, 5.4), K.toon(0x7A5236), at: SIMD3(x, 3.35, 0)) }
        // Round window on the left wall: shows the island's sky texture, so it follows the clock.
        let win = S.translation(-2.98, 1.95, -0.6) * S.rotationY(.pi / 2)
        b.add(S.disc(0.62, 40), K.unlitTexture("sky"), at: SIMD3(0, 0, 0.005), rotation: S.rotationX(.pi / 2), parent: win)
        b.add(S.torus(0.66, 0.08, 14, 48), K.toon(0xC9A24E), at: SIMD3(0, 0, 0.02), parent: win)
        b.add(S.box(1.25, 0.02, 0.02), K.toon(0xC9A24E), at: SIMD3(0, 0, 0.03), parent: win)
        b.add(S.box(0.02, 1.25, 0.02), K.toon(0xC9A24E), at: SIMD3(0, 0, 0.03), parent: win)
        if let e = b.build(name: "room-shell") { root.addChild(e) }
    }

    private var wallColor: UInt32 {
        switch kind {
        case .workshop: return 0xDCE3EA
        case .countingHouse: return 0xEAF3EC
        case .postOffice: return 0xF7EADF
        case .harbor: return 0xE4EFF8
        case .bandstand: return 0xF6E6EE
        case .greenhouse: return 0xE7F4E2
        case .kitchen: return 0xFBEEDC
        case .gym: return 0xE8E9F6
        case .clubhouse: return 0xEDE6F5
        }
    }

    private func buildFurniture() {
        let b = IslandMeshBuilder()
        // Back-wall piece that says what kind of place this is.
        switch kind {
        case .harbor:
            let w = S.translation(1.7, 2.15, -2.45)
            b.add(S.torus(0.38, 0.05, 10, 32), K.toon(0x8A5E3C), at: .zero, parent: w)
            for i in 0..<8 { b.add(S.cylinder(0.025, 0.03, 0.95, 8), K.toon(0x8A5E3C), at: SIMD3(0, 0, 0.01), rotation: S.rotationZ(Float(i) / 8 * .pi * 2), parent: w) }
        case .workshop:
            b.add(S.roundedBox(0.75, 1.9, 0.6, 0.02), K.toon(0x1C1F24), at: SIMD3(1.9, 0.95, -2.15))
            for i in 0..<8 { b.add(S.box(0.025, 0.025, 0.01), K.unlit([0x2BFF88, 0x5FC8FF, 0xFFB02B][i % 3]), at: SIMD3(1.7 + Float(i % 4) * 0.08, 0.5 + Float(i / 4) * 0.6, -1.84)) }
        case .countingHouse:
            for i in 0..<5 { b.add(S.cylinder(0.12, 0.12, 0.05, 20), K.toon(0xF2C94C), at: SIMD3(1.7, 1.25 + Float(i) * 0.055, -2.3)) }
            b.add(S.roundedBox(0.8, 0.06, 0.4, 0.02), K.toon(0x7A5236), at: SIMD3(1.7, 1.2, -2.3))
        default:
            b.add(S.roundedBox(1.3, 0.95, 0.06, 0.02), K.toon(0x7A5236), at: SIMD3(1.5, 2.1, -2.47))
            b.add(S.box(1.14, 0.8, 0.01), K.toon(0xF3E2C0), at: SIMD3(1.5, 2.1, -2.43))
            b.add(S.blob(0.3, seed: 2), K.toon(0x9CC9A0), at: SIMD3(1.35, 2.1, -2.42), scale: SIMD3(1.3, 0.9, 0.05))
        }
        // Bookshelf (back left), rug, round table with mugs, pendant lamp.
        let shelf = S.translation(-1.6, 0, -2.15)
        b.add(S.roundedBox(1.3, 2.2, 0.5, 0.03), K.toon(0xA8754A), at: SIMD3(0, 1.1, 0), parent: shelf)
        b.add(S.box(1.14, 2.04, 0.4), K.toon(0x5A3B25), at: SIMD3(0, 1.1, 0.07), parent: shelf)
        let bookCols: [UInt32] = [0xD8653F, 0x4C6FA8, 0xF2C94C, 0x5E8F7A, 0xE59AB8, 0xF7EBD8, 0x8C6BC2]
        for (row, y) in [Float(0.25), 0.8, 1.35, 1.9].enumerated() {
            b.add(S.box(1.14, 0.04, 0.4), K.toon(0xA8754A), at: SIMD3(0, y - 0.04, 0.07), parent: shelf)
            var x: Float = -0.52, k = row * 10
            while x < 0.48 {
                let bw = 0.06 + Float((k * 37) % 5) * 0.012, bh = 0.3 + Float((k * 13) % 4) * 0.04
                b.add(S.roundedBox(bw, bh, 0.3, 0.01), K.toon(bookCols[k % 7]), at: SIMD3(x + bw / 2, y + bh / 2, 0.1), parent: shelf)
                x += bw + 0.01
                k += 1
            }
        }
        b.add(S.cylinder(1.75, 1.75, 0.02, 48), K.toon(0xE6735A), at: SIMD3(0.1, 0.01, 0.05))
        b.add(S.cylinder(1.45, 1.45, 0.022, 48), K.toon(0xF2C9A0), at: SIMD3(0.1, 0.012, 0.05))
        let ty = Self.tableY
        b.add(S.cylinder(0.85, 0.85, 0.07, 40), K.toon(0xB9824E), at: SIMD3(0.1, ty, 0.05))
        b.add(S.cylinder(0.09, 0.12, ty, 12), K.toon(0xB9824E), at: SIMD3(0.1, ty / 2, 0.05))
        b.add(S.cylinder(0.4, 0.45, 0.04, 24), K.toon(0xB9824E), at: SIMD3(0.1, 0.03, 0.05))
        let mugs: [UInt32] = [0xFFFFFF, 0xF2C94C, 0x7FC8E8, 0xE59AB8]
        for (i, p) in [SIMD2<Float>(-0.35, -0.2), SIMD2(0.55, -0.15), SIMD2(0.45, 0.45), SIMD2(-0.3, 0.45)].enumerated() {
            b.add(S.cylinder(0.075, 0.065, 0.15, 16), K.toon(mugs[i]), at: SIMD3(0.1 + p.x, ty + 0.11, 0.05 + p.y))
            b.add(S.disc(0.06, 14), K.toon(0x6B3A1E), at: SIMD3(0.1 + p.x, ty + 0.186, 0.05 + p.y))
        }
        b.add(S.box(0.62, 0.005, 0.46), K.toon(0xF6E7C8), at: SIMD3(0.12, ty + 0.04, 0.1), rotation: S.rotationY(0.25))
        b.add(S.cylinder(0.01, 0.01, 1.0, 4), K.toon(0x333333), at: SIMD3(0.1, 2.85, 0.05))
        b.add(S.cone(0.32, 0.26, 24, openEnded: true), K.toon(0x2F6B5A), at: SIMD3(0.1, 2.3, 0.05))
        // Plants, barrel with lantern, string lights.
        for (x, z, s) in [(Float(-2.6), Float(-2.1), Float(1.3)), (1.4, -2.25, 0.9), (-2.6, 1.6, 1.1)] {
            b.add(S.cylinder(0.17 * s, 0.13 * s, 0.3 * s, 14), K.toon(0xC9734A), at: SIMD3(x, 0.15 * s, z))
            for i in 0..<7 {
                let fi = Float(i)
                b.add(S.sphere(0.13 * s, 10, 8), K.toon(i % 2 == 0 ? 0x4A9548 : 0x5DAA55),
                      at: SIMD3(x + cos(fi) * 0.1 * s, (0.42 + Float(i % 3) * 0.12) * s, z + sin(fi * 1.7) * 0.1 * s),
                      rotation: S.euler(sin(fi) * 0.6, fi, cos(fi) * 0.6), scale: SIMD3(0.7, 1.4, 0.35))
            }
        }
        b.add(S.cylinder(0.3, 0.3, 0.75, 18), K.toon(0x9C6B45), at: SIMD3(-2.55, 0.375, -1.35))
        b.add(S.cylinder(0.1, 0.12, 0.26, 12), K.unlit(0xFFD78A), at: SIMD3(-2.55, 0.9, -1.35))
        b.add(S.cone(0.14, 0.1, 12), K.toon(0x3B3B3B), at: SIMD3(-2.55, 1.08, -1.35))
        let bulbs: [UInt32] = [0xFF5A5A, 0xFFD24D, 0x5ADB7A, 0x6FB6FF, 0xFFFFFF]
        for i in 0...26 {
            let t = Float(i) / 26, x = -2.95 + t * 5.9, y = 3.05 - pow(sin(t * .pi * 4), 2) * 0.22
            b.add(S.sphere(0.04, 8, 6), K.unlit(bulbs[i % 5]), at: SIMD3(x, y, -2.42))
        }
        b.add(S.sphere(0.09, 12, 8), K.unlit(0xFFF0C0), at: SIMD3(0.1, 2.2, 0.05))
        if let e = b.build(name: "room-furniture") { root.addChild(e) }

        let pendant = PointLight()
        pendant.light.color = .init(islandHex: 0xFFD7A0)
        pendant.light.intensity = 26000
        pendant.light.attenuationRadius = 8
        pendant.position = SIMD3(0.1, 2.1, 0.05)
        root.addChild(pendant)
        let lantern = PointLight()
        lantern.light.color = .init(islandHex: 0xFFB870)
        lantern.light.intensity = 6000
        lantern.light.attenuationRadius = 5
        lantern.position = SIMD3(-2.4, 1.0, -1.1)
        root.addChild(lantern)
    }

    private func stool(at p: SIMD2<Float>) {
        let b = IslandMeshBuilder()
        b.add(S.cylinder(0.26, 0.24, 0.08, 20), K.toon(0x8A5E3C), at: SIMD3(p.x, 0.36, p.y))
        for i in 0..<3 {
            let a = Float(i) * 2.1
            b.add(S.cylinder(0.025, 0.03, 0.36, 6), K.toon(0x8A5E3C), at: SIMD3(p.x + cos(a) * 0.17, 0.18, p.y + sin(a) * 0.17))
        }
        b.add(S.cylinder(0.24, 0.24, 0.06, 20), K.plush(0xE6735A), at: SIMD3(p.x, 0.43, p.y))
        if let e = b.build(name: "stool") { stools.addChild(e) }
    }
}
