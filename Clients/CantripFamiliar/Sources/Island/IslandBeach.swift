import Foundation
import RealityKit
import simd
import UIKit

/// Beach toys on the near-left beach, shared by both themes.
enum IslandToy: String, CaseIterable, Sendable {
    case volleyball, sandcastle, swimRing

    var emoji: String {
        switch self {
        case .volleyball: return "🏐"
        case .sandcastle: return "🏰"
        case .swimRing: return "🛟"
        }
    }

    var title: String {
        switch self {
        case .volleyball: return "Beach volleyball"
        case .sandcastle: return "Sandcastle"
        case .swimRing: return "Swim ring"
        }
    }

    /// What the tag says the players are doing.
    var verb: String {
        switch self {
        case .volleyball: return "volleyball"
        case .sandcastle: return "building"
        case .swimRing: return "floating"
        }
    }

    var slots: Int { self == .volleyball ? 2 : 1 }
}

/// Who is at which toy. Pure bookkeeping (unit-tested); the scene walks bots to their slot.
struct IslandBeachPlay: Equatable, Sendable {
    private(set) var slots: [IslandToy: [String?]] = Dictionary(uniqueKeysWithValues: IslandToy.allCases.map { ($0, Array(repeating: nil, count: $0.slots)) })

    struct Seat: Equatable { var toy: IslandToy; var slot: Int; var bumped: String? }

    /// Give `id` a slot at `toy` (leaving any other toy). When the toy is full, the player in the
    /// first slot makes room and is returned as `bumped`.
    mutating func invite(_ id: String, to toy: IslandToy) -> Seat {
        if let here = slots[toy]?.firstIndex(of: id) { return Seat(toy: toy, slot: here, bumped: nil) }
        leave(id)
        var row = slots[toy] ?? []
        if let free = row.firstIndex(where: { $0 == nil }) {
            row[free] = id
            slots[toy] = row
            return Seat(toy: toy, slot: free, bumped: nil)
        }
        let bumped = row[0]
        row[0] = id
        slots[toy] = row
        return Seat(toy: toy, slot: 0, bumped: bumped)
    }

    /// A free slot at `toy`, if any (bots wandering over on their own never bump anyone).
    func freeSlot(_ toy: IslandToy) -> Int? { slots[toy]?.firstIndex(where: { $0 == nil }) }

    mutating func leave(_ id: String) {
        for toy in IslandToy.allCases {
            if let i = slots[toy]?.firstIndex(of: id) { slots[toy]?[i] = nil }
        }
    }

    mutating func clear() { for toy in IslandToy.allCases { slots[toy] = Array(repeating: nil, count: toy.slots) } }

    func players(_ toy: IslandToy) -> [String] { (slots[toy] ?? []).compactMap { $0 } }

    func seat(of id: String) -> (toy: IslandToy, slot: Int)? {
        for toy in IslandToy.allCases { if let i = slots[toy]?.firstIndex(of: id) { return (toy, i) } }
        return nil
    }

    /// The toy's tag line: real players' names, or an honest empty/night state.
    static func detail(_ toy: IslandToy, names: [String], night: Bool) -> String {
        if night { return "Resting till morning" }
        if names.isEmpty { return "Nobody's playing · drag onto a bot" }
        return "\(names.joined(separator: " & ")) · \(toy.verb)"
    }
}

/// Beach-ball flight: a rally over the net with two players, keep-ups with one. Pure (unit-tested).
enum IslandVolley {
    static let crossing: Double = 1.4     // seconds per trip over the net
    static let keepUp: Double = 1.15      // seconds per bump straight up
    static let window: Double = 0.3       // arm swing lasts this long either side of contact

    /// Ball position `t` seconds into play. `hits` are the players' contact points by slot.
    static func ball(_ t: Double, hits: [Int: SIMD3<Float>]) -> SIMD3<Float>? {
        if let a = hits[0], let b = hits[1] {
            let s = (t / crossing).truncatingRemainder(dividingBy: 2), x = Float(s < 1 ? s : 2 - s)
            return a + (b - a) * x + SIMD3(0, sin(.pi * x) * 1.25, 0)
        }
        guard let p = hits.values.first else { return nil }
        let u = Float((t / keepUp).truncatingRemainder(dividingBy: 1))
        return p + SIMD3(0, 4 * 1.1 * u * (1 - u), 0)
    }

    /// 0…1 arm swing for the player in `slot` (1 = touching the ball).
    static func hit(_ t: Double, slot: Int, hits: [Int: SIMD3<Float>]) -> Float {
        guard hits[slot] != nil else { return 0 }
        let since: Double
        if hits.count >= 2 {
            let s = (t / crossing).truncatingRemainder(dividingBy: 2)
            since = (slot == 0 ? min(s, 2 - s) : abs(s - 1)) * crossing
        } else {
            let u = (t / keepUp).truncatingRemainder(dividingBy: 1)
            since = min(u, 1 - u) * keepUp
        }
        return Float(max(0, 1 - since / window))
    }
}

/// Where the ball was left. Saved so it is still by the net (or wherever play stopped) next time.
struct IslandBallRest {
    static let key = "familiar.island.toys.ballRest"

    static func load(_ defaults: UserDefaults = .standard) -> SIMD2<Float>? {
        guard let a = defaults.array(forKey: key) as? [Double], a.count == 2 else { return nil }
        return SIMD2(Float(a[0]), Float(a[1]))
    }

    static func save(_ p: SIMD2<Float>, _ defaults: UserDefaults = .standard) {
        defaults.set([Double(p.x), Double(p.y)], forKey: key)
    }
}

/// The toys themselves: net, ball, sandcastle, swim ring and a couple of surfboards.
@MainActor
final class IslandBeach {
    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey
    private typealias T = IslandTerrain

    let root = Entity()
    let ball: ModelEntity
    let ring = Entity()
    private(set) var obstacles: [(SIMD2<Float>, Float)] = []
    /// Ground the grass keeps clear of.
    private(set) var clearings: [(SIMD2<Float>, Float)] = []

    private let spots: [IslandToy: [SIMD2<Float>]]
    private let faces: [IslandToy: [SIMD2<Float>]]   // point each player looks at
    private let tagPoints: [IslandToy: SIMD3<Float>]
    private let ringSpot: SIMD2<Float>
    private(set) var ballRest: SIMD2<Float>
    private let defaults: UserDefaults

    // Ball flight state.
    private var hitsKey: [Int] = []
    private var playStart: TimeInterval = 0
    private var blendFrom: SIMD3<Float>?
    private var blendStart: TimeInterval = 0
    private(set) var ringBob: Float = 0

    static let ballRadius: Float = 0.21

    static func deg(_ d: Float) -> Float { d * .pi / 180 }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        let vA = T.shore(angle: Self.deg(97), offset: -1.1), vB = T.shore(angle: Self.deg(107), offset: -1.1)
        let netIn = T.shore(angle: Self.deg(102), offset: -2.2), netOut = T.shore(angle: Self.deg(102), offset: -0.1)
        let castle = T.shore(angle: Self.deg(115), offset: -1.4)
        ringSpot = T.shore(angle: Self.deg(110), offset: 1.0)
        let inland = simd_normalize(-castle)
        let netMid = (netIn + netOut) / 2
        spots = [.volleyball: [vA, vB], .sandcastle: [castle + inland * 0.8], .swimRing: [ringSpot]]
        faces = [.volleyball: [vB, vA], .sandcastle: [castle], .swimRing: [ringSpot + SIMD2(1, 1)]]
        func ground(_ p: SIMD2<Float>) -> Float { max(T.height(p.x, p.y), 0) }
        tagPoints = [.volleyball: SIMD3(netMid.x, ground(netMid) + 2.05, netMid.y),
                     .sandcastle: SIMD3(castle.x, ground(castle) + 1.15, castle.y),
                     .swimRing: SIMD3(ringSpot.x, 0.75, ringSpot.y)]
        // "Rests by the net" until someone plays.
        ballRest = IslandBallRest.load(defaults) ?? netMid + simd_normalize(vA - netMid) * 0.7

        IslandBeach.registerTextures()
        ball = ModelEntity(mesh: .generateSphere(radius: Self.ballRadius), materials: [IslandMaterials.material(K.texture("beach-ball"))])
        ball.name = "beach-ball"
        root.addChild(ball)
        root.addChild(ring)

        let b = IslandMeshBuilder()
        net(b, netIn, netOut)
        sandcastle(b, castle, ry: atan2(inland.x, inland.y))
        for (k, c) in [(Float(0), UInt32(0x3FA9FF)), (1, 0xFF7A3D)] {
            let p = T.shore(angle: Self.deg(91 + k * 1.6), offset: -1.5)
            b.add(S.capsule(0.17, 1.1, 10, 4), K.texture(k == 0 ? "board-blue" : "board-orange"),
                  at: SIMD3(p.x, ground(p) + 0.6, p.y), rotation: S.euler(0.12, 0.5 + k * 0.3, 0.18), scale: SIMD3(1, 1, 0.22))
            obstacles.append((p, 0.35))
        }
        if let e = b.build(name: "beach-toys") { root.addChild(e) }

        let r = IslandMeshBuilder()
        r.add(S.torus(0.4, 0.14, 12, 32), K.texture("swim-ring"), at: .zero, rotation: S.rotationX(.pi / 2))
        r.add(S.torus(0.62, 0.035, 4, 40), K.clear(0xFFFFFF, 0.4), at: SIMD3(0, -0.04, 0), rotation: S.rotationX(.pi / 2))
        if let e = r.build(name: "swim-ring") { ring.addChild(e) }
        ring.position = SIMD3(ringSpot.x, 0.03, ringSpot.y)

        obstacles += [(netIn, 0.25), (netOut, 0.25), (castle, 0.75)]
        clearings = [(vA, 0.9), (vB, 0.9), (netMid, 1.4), (castle, 1.3)]
        placeBall(at: restPoint)
    }

    // MARK: layout queries

    func spot(_ toy: IslandToy, slot: Int) -> SIMD2<Float> { spots[toy]?[min(slot, toy.slots - 1)] ?? .zero }

    /// Heading (radians, 0 = +z) a player in this slot faces.
    func heading(_ toy: IslandToy, slot: Int) -> Float {
        let from = spot(toy, slot: slot), to = faces[toy]?[min(slot, toy.slots - 1)] ?? from + SIMD2(0, 1)
        let d = to - from
        return atan2(d.x, d.y)
    }

    func tagPoint(_ toy: IslandToy) -> SIMD3<Float> { tagPoints[toy] ?? .zero }

    /// Where a player's forearms meet the ball (slot `slot` at the net).
    func contact(slot: Int) -> SIMD3<Float> {
        let p = spot(.volleyball, slot: slot), other = spot(.volleyball, slot: 1 - slot)
        let q = p + simd_normalize(other - p) * 0.4
        return SIMD3(q.x, max(T.height(q.x, q.y), 0) + 0.95, q.y)
    }

    private var restPoint: SIMD3<Float> {
        SIMD3(ballRest.x, max(T.height(ballRest.x, ballRest.y), 0) + Self.ballRadius, ballRest.y)
    }

    // MARK: per frame

    /// Move the ball for the volleyball slots whose players are in place, and bob the ring.
    func update(clock: TimeInterval, volleyers: [Int]) {
        ringBob = sin(Float(clock) * 1.9) * 0.035
        ring.position.y = 0.03 + ringBob
        ring.orientation = simd_quatf(angle: sin(Float(clock) * 1.3) * 0.06, axis: SIMD3(0, 0, 1))
        let key = volleyers.sorted()
        if key != hitsKey {
            blendFrom = ball.position
            blendStart = clock
            playStart = clock
            if key.isEmpty, !hitsKey.isEmpty {
                // Play stopped: the ball drops where it was and stays there.
                ballRest = SIMD2(ball.position.x, ball.position.z)
                IslandBallRest.save(ballRest, defaults)
            }
            hitsKey = key
        }
        let target: SIMD3<Float>
        if key.isEmpty {
            target = restPoint
        } else {
            let hits = Dictionary(uniqueKeysWithValues: key.map { ($0, contact(slot: $0)) })
            target = IslandVolley.ball(clock - playStart, hits: hits) ?? restPoint
        }
        var p = target
        if let from = blendFrom {
            let k = Float(min(1, (clock - blendStart) / 0.5))
            if k >= 1 { blendFrom = nil } else {
                let s = k * k * (3 - 2 * k)
                p = from + (target - from) * s + SIMD3(0, sin(.pi * k) * 0.5, 0)
            }
        }
        placeBall(at: p)
        if !key.isEmpty { ball.orientation = simd_quatf(angle: Float(clock) * 3.1, axis: simd_normalize(SIMD3(1, 0.4, 0.2))) }
    }

    /// Arm swing for a volleyball player this frame.
    func hit(slot: Int, clock: TimeInterval) -> Float {
        guard !hitsKey.isEmpty else { return 0 }
        let hits = Dictionary(uniqueKeysWithValues: hitsKey.map { ($0, contact(slot: $0)) })
        return IslandVolley.hit(clock - playStart, slot: slot, hits: hits)
    }

    /// The ball is still flying to its rest spot or between players.
    var isMoving: Bool { blendFrom != nil || !hitsKey.isEmpty }

    private func placeBall(at p: SIMD3<Float>) { ball.position = p }

    // MARK: models (sizes from the approved beach.js mockup)

    private func net(_ b: IslandMeshBuilder, _ a: SIMD2<Float>, _ c: SIMD2<Float>) {
        let ya = max(T.height(a.x, a.y), 0), yc = max(T.height(c.x, c.y), 0)
        for (p, y) in [(a, ya), (c, yc)] {
            b.add(S.cylinder(0.045, 0.05, 1.6, 8), K.toon(0xF4EBDD), at: SIMD3(p.x, y + 0.8, p.y))
        }
        let base = (ya + yc) / 2, d = c - a, len = simd_length(d)
        let along = SIMD3(d.x, 0, d.y) / len
        let mid = SIMD3((a.x + c.x) / 2, base, (a.y + c.y) / 2)
        let rot = S.orient(along)
        for h in stride(from: Float(1.05), through: 1.45, by: 0.1) {
            b.add(S.cylinder(0.008, 0.008, len, 4), K.toon(0xFFFFFF), at: mid + SIMD3(0, h, 0), rotation: rot)
        }
        b.add(S.box(len, 0.06, 0.02), K.toon(0xFFFFFF), at: mid + SIMD3(0, 1.53, 0), rotation: S.rotationY(-atan2(d.y, d.x)))
        var s: Float = -len / 2 + 0.1
        while s < len / 2 {
            b.add(S.cylinder(0.007, 0.007, 0.46, 4), K.toon(0xFFFFFF), at: mid + along * s + SIMD3(0, 1.27, 0))
            s += 0.14
        }
    }

    private func sandcastle(_ b: IslandMeshBuilder, _ p: SIMD2<Float>, ry: Float) {
        let g = S.translation(p.x, max(T.height(p.x, p.y), 0), p.y) * S.rotationY(ry)
        let sand = K.toon(0xE9C98F)
        b.add(S.cylinder(0.5, 0.58, 0.22, 20), sand, at: SIMD3(0, 0.11, 0), parent: g)
        b.add(S.roundedBox(0.5, 0.26, 0.5, 0.03), sand, at: SIMD3(0, 0.34, 0), parent: g)
        for (x, z) in [(Float(-0.3), Float(-0.3)), (0.3, -0.3), (-0.3, 0.3), (0.3, 0.3)] {
            b.add(S.cylinder(0.1, 0.12, 0.42, 12), sand, at: SIMD3(x, 0.43, z), parent: g)
            for k in 0..<4 {
                let a = Float(k) * .pi / 2
                b.add(S.box(0.05, 0.05, 0.05), sand, at: SIMD3(x + cos(a) * 0.08, 0.66, z + sin(a) * 0.08), parent: g)
            }
        }
        b.add(S.cone(0.14, 0.26, 12), sand, at: SIMD3(0, 0.6, 0), parent: g)
        b.add(S.cylinder(0.008, 0.008, 0.3, 4), K.toon(0x8A5E3C), at: SIMD3(0, 0.85, 0), parent: g)
        b.add(S.box(0.14, 0.09, 0.01), K.toon(0xFF4FD8), at: SIMD3(0.07, 0.95, 0), parent: g)
        // bucket, spade, starfish
        b.add(S.cylinder(0.17, 0.13, 0.3, 18), K.toon(0xFF5A4F), at: SIMD3(0.85, 0.15, 0.25), parent: g)
        b.add(S.torus(0.17, 0.01, 6, 20, arc: .pi), K.toon(0xFFD23F), at: SIMD3(0.85, 0.3, 0.25), parent: g)
        b.add(S.cylinder(0.015, 0.015, 0.36, 6), K.toon(0x3FA9FF), at: SIMD3(-0.75, 0.05, 0.35), rotation: S.euler(-1.45, 0.4, 0), parent: g)
        b.add(S.roundedBox(0.12, 0.14, 0.02, 0.01), K.toon(0x3FA9FF), at: SIMD3(-0.75, 0.03, 0.62), rotation: S.euler(-1.45, 0.4, 0), parent: g)
        for i in 0..<3 {
            b.add(S.cone(0.05, 0.02, 5), K.toon(0xFF8A5C), at: SIMD3(-0.6 + Float(i) * 0.3, 0.012, -0.55 + Float(i % 2) * 0.2), parent: g)
        }
    }

    private static var texturesRegistered = false
    private static func registerTextures() {
        guard !texturesRegistered else { return }
        texturesRegistered = true
        func stripes(_ cols: [UInt32], vertical: Bool) -> CGImage? {
            IslandTextures.image(width: 96, height: 32) { x, y in
                let i = vertical ? x * cols.count / 96 : y * cols.count / 32
                return cols[min(i, cols.count - 1)]
            }
        }
        IslandTextures.register("beach-ball") { stripes([0xFF4F5E, 0xFFFFFF, 0xFFD23F, 0xFFFFFF, 0x3FA9FF, 0xFFFFFF], vertical: true) }
        IslandTextures.register("swim-ring") { stripes([0xFF4F5E, 0xFFFFFF, 0xFF4F5E, 0xFFFFFF, 0xFF4F5E, 0xFFFFFF, 0xFF4F5E, 0xFFFFFF], vertical: true) }
        IslandTextures.register("board-blue") { stripes([0xFFFFFF, 0x3FA9FF, 0xFFFFFF], vertical: false) }
        IslandTextures.register("board-orange") { stripes([0xFFFFFF, 0xFF7A3D, 0xFFFFFF], vertical: false) }
    }
}
