import Foundation
import RealityKit
import simd

/// How a villager looks. Our own cozy cast (no third-party characters): upright plush animals with
/// big heads and job outfits, plus Pip — a kid in a hood. Stored per bot so the owner can edit it.
struct IslandVillagerLook: Codable, Equatable, Hashable, Sendable {
    var species: String = "bear"   // kid cat owl rabbit raccoon bat bear hamster
    var fur: UInt32 = 0xB7CC7C
    var inner: UInt32? = nil
    var muzzle: UInt32? = nil
    var mask: UInt32? = nil
    var top: String? = nil          // blazer vest shirt overalls hoodie tank
    var topC: UInt32? = nil
    var top2: UInt32? = nil
    var acc: String? = nil          // tie glasses backpack headphones apron
    var bow: UInt32? = nil
    var hat: String? = nil          // explorer straw hardhat chef sweatband beanie
    var hatC: UInt32? = nil
    var tail: String? = nil         // thin puff ball ringed
    var hood: String? = nil         // dino starry panda fox
    var pattern: String? = nil      // stripes
    var pattern2: UInt32? = nil

    static let species = ["cat", "owl", "rabbit", "raccoon", "bat", "bear", "hamster"]
    static let tops = ["blazer", "vest", "shirt", "overalls", "hoodie", "tank"]
    static let hats = ["none", "explorer", "straw", "hardhat", "chef", "sweatband", "beanie"]
    static let accessories = ["none", "tie", "glasses", "backpack", "headphones", "apron"]
    static let hoods = ["none", "dino", "starry", "panda", "fox"]
    static let furPalette: [UInt32] = [0xA488DA, 0x55B08F, 0x8FB2EC, 0xA2AAB3, 0xEE93B8, 0xB7CC7C, 0xF2C375, 0x72D3D2, 0xF29B7A, 0xC9A27E]
    static let clothPalette: [UInt32] = [0x2F3558, 0xF4EEDF, 0xE6D3A6, 0xF2EFE6, 0x3F3A58, 0xFFF6E6, 0xFF7A66, 0x3F6DB5, 0xB9824E, 0x6CC765]
}

/// Hood outfits (any villager can wear one; Pip's default is Dino; Ember lives on as Fox Hood).
struct IslandHood {
    let main: UInt32, light: UInt32, dark: UInt32, extra: String, label: String
    static let all: [String: IslandHood] = [
        "dino": IslandHood(main: 0x6CC765, light: 0xB2EA94, dark: 0x3E9A4B, extra: "dino", label: "Dino Onesie"),
        "starry": IslandHood(main: 0x4A50A8, light: 0x8A90DD, dark: 0x2D3270, extra: "stars", label: "Starry Plush"),
        "panda": IslandHood(main: 0xF6F3EE, light: 0xFFFFFF, dark: 0x2E2D33, extra: "panda", label: "Panda Kitty"),
        "fox": IslandHood(main: 0xEF8545, light: 0xFFF1E2, dark: 0xC0622E, extra: "fox", label: "Fox Hood"),
    ]
}

enum IslandCast {
    /// Original cast from the approved mockups; real bots are matched to one of these by role.
    static let presets: [String: IslandVillagerLook] = [
        "pip": .init(species: "kid", fur: 0xFDE3CF, hood: "dino"),
        "quill": .init(species: "cat", fur: 0xA488DA, inner: 0xF6C6DA, muzzle: 0xF3EDFB, top: "blazer", topC: 0x2F3558, acc: "tie", tail: "thin"),
        "penny": .init(species: "owl", fur: 0x55B08F, muzzle: 0xE6F6EE, top: "vest", topC: 0xF4EEDF, top2: 0x2F7D5E, acc: "glasses", bow: 0xB8343F),
        "atlas": .init(species: "rabbit", fur: 0x8FB2EC, inner: 0xF6C6DA, muzzle: 0xF2F6FF, top: "shirt", topC: 0xE6D3A6, acc: "backpack", hat: "explorer", tail: "puff"),
        "bolt": .init(species: "raccoon", fur: 0xA2AAB3, muzzle: 0xF0F2F4, mask: 0x5E6670, top: "overalls", topC: 0xF2EFE6, top2: 0x3F6DB5, hat: "hardhat", tail: "ringed"),
        "echo": .init(species: "bat", fur: 0xEE93B8, inner: 0xFFD1E2, muzzle: 0xFFEFF5, top: "hoodie", topC: 0x3F3A58, acc: "headphones"),
        "sage": .init(species: "bear", fur: 0xB7CC7C, muzzle: 0xF6F2DA, top: "overalls", topC: 0xFFF6E6, top2: 0xB9824E, hat: "straw", tail: "ball"),
        "basil": .init(species: "hamster", fur: 0xF2C375, muzzle: 0xFFF5E2, top: "shirt", topC: 0xFFFFFF, acc: "apron", hat: "chef", tail: "ball"),
        "juno": .init(species: "rabbit", fur: 0x72D3D2, inner: 0xFFC9DC, muzzle: 0xF0FFFF, top: "tank", topC: 0xFF7A66, hat: "sweatband", tail: "puff", pattern: "stripes", pattern2: 0xFFFFFF),
    ]

    /// Role keywords → cast look. First match wins; order is most specific first.
    static let roleMatches: [(keywords: [String], preset: String)] = [
        (["finance", "money", "bills", "budget", "spend", "bank"], "penny"),
        (["travel", "trip", "flight", "hotel"], "atlas"),
        (["homelab", "home ops", "smart home", "nas", "docker", "unifi", "devops", "infra"], "bolt"),
        (["music", "dj", "festival ops", "bass compass", "podcast", "audio"], "echo"),
        (["career", "job", "interview", "resume", "mail", "inbox", "letters", "writing"], "quill"),
        (["garden", "plant", "health", "wellness"], "sage"),
        (["food", "cook", "recipe", "meal", "kitchen"], "basil"),
        (["fitness", "sport", "workout", "game"], "juno"),
    ]

    /// Map a real bot to a cast look by role, or nil when nothing fits (then it gets a generated look).
    static func matchedPreset(name: String, subtitle: String) -> String? {
        let text = "\(name) \(subtitle)".lowercased()
        return roleMatches.first { entry in entry.keywords.contains { text.contains($0) } }?.preset
    }

    /// Stable generated look from the bot's ID (different bots get different looks; same bot is stable).
    static func generatedLook(seed: String) -> IslandVillagerLook {
        var h: UInt64 = 1469598103934665603
        for b in seed.utf8 { h = (h ^ UInt64(b)) &* 1099511628211 }
        func pick<T>(_ a: [T], _ shift: UInt64) -> T { a[Int((h >> shift) % UInt64(a.count))] }
        var look = IslandVillagerLook()
        look.species = pick(IslandVillagerLook.species, 3)
        look.fur = pick(IslandVillagerLook.furPalette, 9)
        look.muzzle = IslandColor.mix(look.fur, 0xFFFFFF, 0.8)
        look.inner = 0xF6C6DA
        look.top = pick(["shirt", "hoodie", "vest", "overalls", "blazer", "tank"], 15)
        look.topC = pick(IslandVillagerLook.clothPalette, 21)
        look.top2 = pick([0x3F6DB5, 0xB9824E, 0x2F7D5E, 0xC9404F], 27)
        let hat = pick(["none", "beanie", "straw", "explorer", "none", "sweatband"], 33)
        look.hat = hat == "none" ? nil : hat
        look.hatC = pick([0xE0574E, 0x4C6FA8, 0xF2C94C, 0x6CC765], 39)
        let acc = pick(["none", "glasses", "headphones", "backpack", "tie", "none"], 45)
        look.acc = acc == "none" ? nil : acc
        if look.species == "raccoon" { look.mask = IslandColor.scaled(look.fur, 0.55) }
        look.tail = ["rabbit": "puff", "cat": "thin", "raccoon": "ringed", "bear": "ball", "hamster": "ball"][look.species]
        return look
    }
}

/// Built villager with the joints the walk cycle animates.
@MainActor
final class IslandVillagerRig {
    let root = Entity()
    let body = Entity()
    let head = Entity()
    let armL = Entity(), armR = Entity()
    let legL = Entity(), legR = Entity()
    let scale: Float
    var restArm: (l: SIMD2<Float>, r: SIMD2<Float>) = (SIMD2(14, 0), SIMD2(14, 0))

    init(look: IslandVillagerLook, scale: Float) {
        self.scale = scale
        root.addChild(body)
        body.addChild(head)
        for (pivot, x) in [(armL, Float(-0.135)), (armR, 0.135)] { pivot.position = SIMD3(x, 0.37, 0); body.addChild(pivot) }
        for (pivot, x) in [(legL, Float(-0.065)), (legR, 0.065)] { pivot.position = SIMD3(x, 0.13, 0); body.addChild(pivot) }
        root.scale = SIMD3(repeating: scale)
        IslandVillagerBuilder(look: look, rig: self).build()
        pose(arms: restArm, legs: (0, 0))
    }

    /// Arms are (out, forward) in degrees like the mockup; legs swing forward in degrees.
    func pose(arms: (l: SIMD2<Float>, r: SIMD2<Float>), legs: (Float, Float), bob: Float = 0) {
        func armQ(_ side: Float, _ a: SIMD2<Float>) -> simd_quatf {
            // three.js order 'ZXY': R = Rz * Rx * Ry
            simd_quatf(angle: side * a.x * .pi / 180, axis: SIMD3(0, 0, 1)) * simd_quatf(angle: -a.y * .pi / 180, axis: SIMD3(1, 0, 0))
        }
        armL.orientation = armQ(-1, arms.l)
        armR.orientation = armQ(1, arms.r)
        legL.orientation = simd_quatf(angle: -legs.0 * .pi / 180, axis: SIMD3(1, 0, 0))
        legR.orientation = simd_quatf(angle: -legs.1 * .pi / 180, axis: SIMD3(1, 0, 0))
        body.position.y = bob
    }

    /// Walk cycle: phase in radians, amount 0…1 (blends to rest when stopping).
    func walk(phase: Float, amount: Float) {
        let s = sin(phase) * amount
        let leg: Float = 32 * s
        let arm: Float = 38 * s
        pose(arms: (SIMD2(restArm.l.x, restArm.l.y - arm), SIMD2(restArm.r.x, restArm.r.y + arm)),
             legs: (leg, -leg), bob: abs(cos(phase)) * 0.018 * amount)
        head.orientation = simd_quatf(angle: sin(phase) * 0.05 * amount, axis: SIMD3(0, 0, 1))
    }

    /// Dance on the Fest floor: bounce, alternating raised arms, a little head bob. `style` varies moves.
    func dance(_ t: Float, style: Int) {
        let beat = t * 2 * .pi * 2            // two beats a second
        let up = 120 + 40 * sin(beat), down = 40 + 30 * sin(beat + .pi)
        let arms: (l: SIMD2<Float>, r: SIMD2<Float>)
        switch style % 3 {
        case 0: arms = (SIMD2(up, 20), SIMD2(down, 30))                       // pumping
        case 1: arms = (SIMD2(150 + 15 * sin(beat), 5), SIMD2(150 + 15 * sin(beat + .pi), 5)) // hands up
        default: arms = (SIMD2(30, 60 + 30 * sin(beat)), SIMD2(30, 60 - 30 * sin(beat)))      // shuffle
        }
        let step = 14 * sin(beat / 2)
        pose(arms: arms, legs: (step, -step), bob: abs(sin(beat)) * 0.04)
        head.orientation = simd_quatf(angle: sin(beat) * 0.12, axis: SIMD3(0, 0, 1))
    }

    /// Glowing headphones for the silent disco (built on first use).
    private var discoPhones: Entity?
    func setHeadphones(_ on: Bool) {
        if on, discoPhones == nil {
            let b = IslandMeshBuilder()
            let band = IslandMaterialKey.toon(0x2A2733)
            b.add(IslandShapes.torus(0.31, 0.02, 8, 36, arc: .pi), band, at: SIMD3(0, 0.66, 0))
            for s: Float in [-1, 1] {
                b.add(IslandShapes.cylinder(0.075, 0.075, 0.06, 18), band, at: SIMD3(s * 0.3, 0.66, 0), rotation: IslandShapes.rotationZ(.pi / 2))
                b.add(IslandShapes.torus(0.065, 0.014, 6, 18), .unlit(0x6F9BFF), at: SIMD3(s * 0.333, 0.66, 0), rotation: IslandShapes.rotationY(.pi / 2))
            }
            if let e = b.build(name: "disco-phones") { head.addChild(e); discoPhones = e }
        }
        discoPhones?.isEnabled = on
    }

    /// Beach volleyball: ready stance with forearms together; `hit` 0…1 swings them up through the
    /// ball (1 = contact) and straightens the knees.
    func bump(_ hit: Float) {
        let forward = 35 + 100 * hit
        pose(arms: (SIMD2(10, forward), SIMD2(10, forward)), legs: (10 * (1 - hit), 10 * (1 - hit)), bob: -0.035 * (1 - hit))
        head.orientation = simd_quatf(angle: -0.25 * hit, axis: SIMD3(1, 0, 0))
    }

    /// Sandcastle: crouched, patting the sand with alternating hands.
    func pat(_ t: Float) {
        let a = sin(t * 7)
        pose(arms: (SIMD2(12, 70 + 28 * a), SIMD2(12, 70 - 28 * a)), legs: (45, 45), bob: -0.08)
        head.orientation = simd_quatf(angle: 0.25, axis: SIMD3(1, 0, 0))
    }

    /// Swim ring: arms over the ring, paddling slowly.
    func paddle(_ t: Float) {
        let a = sin(t * 3)
        pose(arms: (SIMD2(60 + 10 * a, 25 + 20 * a), SIMD2(60 - 10 * a, 25 - 20 * a)), legs: (0, 0))
        head.orientation = simd_quatf(angle: sin(t * 1.3) * 0.08, axis: SIMD3(0, 0, 1))
    }

    /// Wave hello (tap feedback) at t seconds into the gesture.
    func wave(_ t: Float) {
        let a = 150 + 18 * sin(t * 12)
        pose(arms: (restArm.l, SIMD2(a, 10)), legs: (0, 0))
    }
}

/// Port of `makeVillager` (chars_cozy.js): same proportions and parts, merged per limb.
@MainActor
private struct IslandVillagerBuilder {
    let look: IslandVillagerLook
    unowned let rig: IslandVillagerRig

    private typealias S = IslandShapes
    private typealias K = IslandMaterialKey
    // head ellipsoid
    private let HY: Float = 0.66, HA: Float = 0.29, HB: Float = 0.255, HC: Float = 0.27

    private func hz(_ x: Float, _ y: Float) -> Float {
        HC * sqrt(max(0, 1 - (x / HA) * (x / HA) - ((y - HY) / HB) * ((y - HY) / HB)))
    }

    func build() {
        let c = look
        let hood = c.hood.flatMap { IslandHood.all[$0] }
        let body = IslandMeshBuilder(), head = IslandMeshBuilder()
        let fur = K.plush(c.fur), furD = K.plush(IslandColor.scaled(c.fur, 0.82))

        // torso (pear lathe)
        let prof: [SIMD2<Float>] = [SIMD2(0, 0.12), SIMD2(0.125, 0.125), SIMD2(0.155, 0.19), SIMD2(0.152, 0.29), SIMD2(0.128, 0.37), SIMD2(0.08, 0.425), SIMD2(0, 0.44)]
        let smoothProf = Self.spline(prof, 20)
        func tr(_ y: Float) -> Float {
            for i in 1..<prof.count where y <= prof[i].y {
                let a = prof[i - 1], b = prof[i]
                return a.x + (b.x - a.x) * (y - a.y) / (b.y - a.y)
            }
            return 0
        }
        let topCol = hood?.main ?? c.topC ?? c.fur
        let topMat: K
        if let pattern = c.pattern {
            let name = "pattern-\(pattern)-\(String(topCol, radix: 16))-\(String(c.pattern2 ?? 0xFFFFFF, radix: 16))"
            let a = topCol, b = c.pattern2 ?? 0xFFFFFF
            IslandTextures.register(name) {
                IslandTextures.image(width: 8, height: 64) { _, y in (y / 8) % 2 == 0 ? a : b }
            }
            topMat = K.texture(name)
        } else {
            topMat = K.plush(topCol)
        }
        body.add(S.lathe(smoothProf, 36), topMat)
        if let hood {
            body.add(S.sphere(0.1, 18, 12), K.plush(hood.light), at: SIMD3(0, 0.24, tr(0.24) - 0.035), scale: SIMD3(1, 1.15, 0.45))
        }
        switch c.top {
        case "overalls":
            let pm = K.plush(c.top2 ?? 0x3F6DB5)
            body.add(S.cylinder(tr(0.26) + 0.006, tr(0.13) + 0.006, 0.14, 36), pm, at: SIMD3(0, 0.19, 0))
            body.add(S.box(0.15, 0.1, 0.03), pm, at: SIMD3(0, 0.3, tr(0.3) - 0.004))
            for s: Float in [-1, 1] {
                body.add(S.box(0.03, 0.17, 0.02), pm, at: SIMD3(s * 0.06, 0.34, tr(0.34) - 0.004), rotation: S.rotationX(-0.35))
                body.add(S.sphere(0.012, 8, 6), K.toon(0xF2C94C), at: SIMD3(s * 0.06, 0.33, tr(0.33) + 0.012))
            }
        case "vest":
            let vm = K.plush(c.top2 ?? 0x2F7D5E)
            for s: Float in [-1, 1] {
                let start: Float = s > 0 ? 0.28 : .pi - 0.28 - 2.4
                body.add(S.cylinder(tr(0.38) + 0.008, tr(0.15) + 0.008, 0.24, 30, openEnded: true, thetaStart: start, thetaLength: 2.4), vm, at: SIMD3(0, 0.26, 0))
            }
        case "blazer":
            for s: Float in [-1, 1] {
                body.add(S.box(0.035, 0.13, 0.02), K.plush(IslandColor.scaled(topCol, 0.75)), at: SIMD3(s * 0.045, 0.35, tr(0.35) + 0.002), rotation: S.rotationZ(s * 0.35))
            }
            body.add(S.box(0.05, 0.13, 0.015), K.toon(0xFFFFFF), at: SIMD3(0, 0.35, tr(0.35) - 0.006))
        case "hoodie":
            body.add(S.torus(0.13, 0.04, 8, 28), topMat, at: SIMD3(0, 0.41, -0.05), rotation: S.rotationX(.pi / 2 + 0.5))
            body.add(S.box(0.13, 0.06, 0.02), K.plush(IslandColor.scaled(topCol, 0.8)), at: SIMD3(0, 0.22, tr(0.22) - 0.002))
            for s: Float in [-1, 1] { body.add(S.cylinder(0.006, 0.006, 0.08, 6), K.toon(0xFFFFFF), at: SIMD3(s * 0.035, 0.36, tr(0.36) + 0.006)) }
        default: break
        }
        if c.acc == "tie" { body.add(S.box(0.035, 0.11, 0.012), K.toon(0xC9404F), at: SIMD3(0, 0.33, tr(0.33) + 0.006)) }
        if let bow = c.bow {
            for s: Float in [-1, 1] { body.add(S.cone(0.03, 0.06, 10), K.toon(bow), at: SIMD3(s * 0.03, 0.405, tr(0.405) + 0.02), rotation: S.rotationZ(s * .pi / 2)) }
        }
        if c.acc == "apron" {
            body.add(S.sphere(1, 20, 14), K.plush(0xFFFFFF), at: SIMD3(0, 0.24, tr(0.24) - 0.03), scale: SIMD3(0.13, 0.12, 0.05))
            body.add(S.box(0.06, 0.035, 0.01), K.toon(0xE9DCC8), at: SIMD3(0, 0.22, tr(0.22) + 0.018))
        }
        if c.acc == "backpack" {
            body.add(S.roundedBox(0.2, 0.22, 0.1, 0.03), K.plush(0xB5553A), at: SIMD3(0, 0.27, -0.16))
            body.add(S.roundedBox(0.16, 0.08, 0.03, 0.01), K.plush(0x96452F), at: SIMD3(0, 0.22, -0.215))
        }

        // head
        let faceCol = c.fur
        if let hood {
            head.add(S.sphere(1, 36, 24), K.plush(hood.main), at: SIMD3(0, HY, 0), scale: SIMD3(HA + 0.012, HB + 0.012, HC + 0.012))
            let fz = HC + 0.012 - 0.055
            head.add(S.sphere(1, 30, 20), K.plush(faceCol), at: SIMD3(0, HY - 0.025, fz - 0.03), scale: SIMD3(0.2, 0.175, 0.1))
            head.add(S.torus(0.2, 0.028, 10, 44), K.plush(hood.light), at: SIMD3(0, HY - 0.025, fz + 0.005), scale: SIMD3(1, 0.875, 1))
            addHoodExtras(hood: hood, head: head, body: body, fz: fz, tr: tr)
        } else {
            head.add(S.sphere(1, 36, 24), fur, at: SIMD3(0, HY, 0), scale: SIMD3(HA, HB, HC))
        }
        func faceZ(_ x: Float, _ y: Float) -> Float {
            if hood != nil {
                let e = max(0, 1 - (x / 0.2) * (x / 0.2) - ((y - (HY - 0.025)) / 0.175) * ((y - (HY - 0.025)) / 0.175))
                return max((HC - 0.073) + 0.1 * sqrt(e), 0)
            }
            return hz(x, y)
        }
        let sp = c.species
        if let mask = c.mask {
            for s: Float in [-1, 1] {
                head.add(S.sphere(1, 16, 12), K.plush(mask), at: SIMD3(s * 0.11, HY + 0.005, hz(s * 0.11, HY) - 0.042),
                         rotation: S.rotationZ(s * 0.3), scale: SIMD3(0.09, 0.055, 0.04))
            }
        }
        let eyeY = hood != nil ? HY - 0.005 : HY + 0.02, eyeX: Float = hood != nil ? 0.075 : 0.1
        for s: Float in [-1, 1] {
            let ez = faceZ(s * eyeX, eyeY)
            head.add(S.sphere(0.035, 14, 10), K.glossy(0x1E1A22), at: SIMD3(s * eyeX, eyeY, ez - 0.006), scale: SIMD3(0.85, 1.15, 0.5))
            head.add(S.sphere(0.011, 8, 6), K.unlit(0xFFFFFF), at: SIMD3(s * eyeX + 0.01, eyeY + 0.018, ez + 0.012))
            let bx: Float = hood != nil ? 0.12 : 0.165, by: Float = hood != nil ? HY - 0.06 : HY - 0.045
            head.add(S.sphere(0.03, 12, 8), K.clear(0xFF8FA0, 0.55), at: SIMD3(s * bx, by, faceZ(s * bx, by) - 0.004), scale: SIMD3(1.2, 0.6, 0.3))
        }
        var mouthY: Float? = hood != nil ? HY - 0.085 : HY - 0.1
        var mouthZ = faceZ(0, mouthY ?? 0)
        let muzzleSizes: [String: SIMD3<Float>] = ["cat": SIMD3(0.085, 0.06, 0.06), "raccoon": SIMD3(0.09, 0.065, 0.085), "bear": SIMD3(0.1, 0.075, 0.08),
                                                   "hamster": SIMD3(0.09, 0.065, 0.06), "rabbit": SIMD3(0.075, 0.055, 0.055), "bat": SIMD3(0.07, 0.05, 0.05)]
        if hood == nil, let sz = muzzleSizes[sp] {
            let my = HY - 0.075, mz = hz(0, my) - sz.z * 0.45
            head.add(S.sphere(1, 20, 14), K.plush(c.muzzle ?? 0xFFFFFF), at: SIMD3(0, my, mz), scale: sz)
            let noseC: UInt32 = ["cat": 0xF08AA6, "rabbit": 0xF08AA6, "bat": 0x6A3A4C][sp] ?? 0x3A2A2E
            head.add(S.sphere(0.024, 12, 8), K.glossy(noseC), at: SIMD3(0, my + sz.y * 0.45, mz + sz.z * 0.9), scale: SIMD3(1.25, 0.8, 0.8))
            mouthY = my - sz.y * 0.25
            mouthZ = mz + sz.z * 0.92
        } else if hood == nil, sp == "owl" {
            for s: Float in [-1, 1] { head.add(S.sphere(1, 16, 12), K.plush(c.muzzle ?? 0xFFFFFF), at: SIMD3(s * 0.1, eyeY, hz(s * 0.1, eyeY) - 0.03), scale: SIMD3(0.085, 0.09, 0.05)) }
            head.add(S.cone(0.028, 0.06, 10), K.toon(0xF2B544), at: SIMD3(0, HY - 0.05, hz(0, HY - 0.05) + 0.015), rotation: S.rotationX(.pi / 2 + 0.6))
            mouthY = nil
        } else if hood == nil {
            head.add(S.sphere(0.014, 10, 8), K.toon(0xE79A86), at: SIMD3(0, HY - 0.04, hz(0, HY - 0.04)))
        } else {
            head.add(S.sphere(0.013, 10, 8), K.toon(0xE48B7A), at: SIMD3(0, HY - 0.045, faceZ(0, HY - 0.045)))
        }
        if let my = mouthY {
            head.add(S.torus(0.018, 0.005, 6, 12, arc: .pi), K.toon(0x3A2A2E), at: SIMD3(0, my, mouthZ + 0.001), rotation: S.rotationZ(.pi))
        }
        // ears
        if hood == nil { addEars(head: head, fur: fur, furD: furD, sp: sp) }
        // tails
        switch c.tail {
        case "thin":
            body.add(S.tube([SIMD3(0, 0.16, -0.12), SIMD3(0.05, 0.12, -0.26), SIMD3(0.12, 0.25, -0.33), SIMD3(0.1, 0.36, -0.3)], radius: 0.025, segments: 20, radial: 8), fur)
        case "puff": body.add(S.sphere(0.05, 14, 10), K.plush(0xFFFFFF), at: SIMD3(0, 0.17, -0.15))
        case "ball": body.add(S.sphere(0.04, 12, 8), fur, at: SIMD3(0, 0.17, -0.15))
        case "ringed":
            let d = simd_normalize(SIMD3<Float>(0.15, 0.25, -1))
            for i in 0..<5 {
                let p = SIMD3<Float>(0, 0.17, -0.12) + d * (0.05 + Float(i) * 0.055)
                let r = 0.05 - Float(i) * 0.004
                body.add(S.cylinder(r, r, 0.055, 14), i % 2 == 1 ? K.plush(c.mask ?? 0x5E6670) : fur, at: p, rotation: S.orient(d))
            }
        default: break
        }
        addHat(head: head)
        if c.acc == "glasses" {
            let f = K.toon(0x2D2D2D)
            for s: Float in [-1, 1] { head.add(S.torus(0.045, 0.007, 6, 22), f, at: SIMD3(s * eyeX, eyeY, faceZ(s * eyeX, eyeY) + 0.012)) }
            head.add(S.box(0.05, 0.008, 0.008), f, at: SIMD3(0, eyeY + 0.005, faceZ(0, eyeY) + 0.018))
        }
        if c.acc == "headphones" {
            let k = K.toon(0x2A2733)
            head.add(S.torus(0.3, 0.018, 8, 36, arc: .pi), k, at: SIMD3(0, HY, 0))
            for s: Float in [-1, 1] {
                head.add(S.cylinder(0.065, 0.065, 0.05, 18), k, at: SIMD3(s * 0.29, HY, 0), rotation: S.rotationZ(.pi / 2))
                head.add(S.torus(0.06, 0.01, 6, 18), K.unlit(0x6FFFEA), at: SIMD3(s * 0.318, HY, 0), rotation: S.rotationY(.pi / 2))
            }
        }
        // arms & legs
        let sleeve: K = ((c.top == "tank" || c.top == nil) && hood == nil) ? fur : (c.top == "overalls" || c.top == "vest" ? K.plush(topCol) : topMat)
        let hand: K = hood.map { K.plush($0.light) } ?? fur
        for pivot in [rig.armL, rig.armR] {
            let arm = IslandMeshBuilder()
            arm.add(S.capsule(0.04, 0.09, 12, 5), sleeve, at: SIMD3(0, -0.07, 0))
            arm.add(S.sphere(0.045, 14, 10), hand, at: SIMD3(0, -0.15, 0))
            if let e = arm.build(name: "arm") { pivot.addChild(e) }
        }
        let legM: K = hood.map { K.plush($0.main) } ?? (c.top == "overalls" ? K.plush(c.top2 ?? 0x3F6DB5) : furD)
        let footM: K = hood.map { K.plush($0.dark) } ?? furD
        for pivot in [rig.legL, rig.legR] {
            let leg = IslandMeshBuilder()
            leg.add(S.capsule(0.045, 0.05, 12, 5), legM, at: SIMD3(0, -0.05, 0))
            leg.add(S.sphere(0.055, 14, 10), footM, at: SIMD3(0, -0.105, 0.02), scale: SIMD3(1, 0.6, 1.35))
            if let e = leg.build(name: "leg") { pivot.addChild(e) }
        }
        if let e = body.build(name: "body") { rig.body.addChild(e) }
        if let e = head.build(name: "head") { rig.head.addChild(e) }
    }

    private func addHoodExtras(hood: IslandHood, head: IslandMeshBuilder, body: IslandMeshBuilder, fz: Float, tr: (Float) -> Float) {
        switch hood.extra {
        case "dino":
            for k in 0..<7 {
                let a = (32 + Float(k) * 116 / 6) * .pi / 180
                head.add(S.cone(0.022, 0.05, 8), K.toon(0xFFFFFF), at: SIMD3(cos(a) * 0.19, HY - 0.025 + sin(a) * 0.165, fz + 0.03), rotation: S.rotationZ(a + .pi / 2))
            }
            for s: Float in [-1, 1] {
                head.add(S.sphere(0.045, 14, 10), K.plush(0xFFFFFF), at: SIMD3(s * 0.1, HY + 0.215, 0.12), scale: SIMD3(1, 1, 0.7))
                head.add(S.sphere(0.022, 10, 8), K.glossy(0x1E1A22), at: SIMD3(s * 0.1, HY + 0.22, 0.152))
            }
            for (k, spec) in [(Float(12), Float(1.0)), (42, 1.1), (72, 1.05), (102, 0.9)].enumerated() {
                let a = spec.0 * .pi / 180, s = spec.1
                let d = SIMD3<Float>(0, cos(a), -sin(a))
                var p = SIMD3<Float>(0, HY + d.y * (HB + 0.01), d.z * (HC + 0.01))
                let dir = simd_normalize(d + (SIMD3<Float>(0, 1, -0.3) - d) * 0.45)
                p += d * 0.03
                head.add(S.cone(0.05 * s, 0.11 * s, 12), K.plush(IslandColor.mix(0xFFCC4D, 0xF08A24, Float(k) / 4)), at: p, rotation: S.orient(dir))
            }
            for (y, s) in [(Float(0.33), Float(0.9)), (0.22, 0.75)] {
                body.add(S.cone(0.04 * s, 0.09 * s, 12), K.plush(0xF08A24), at: SIMD3(0, y, -tr(y) - 0.02), rotation: S.orient(SIMD3(0, 0.8, -1)))
            }
            body.add(S.cone(0.1, 0.3, 18), K.plush(hood.main), at: SIMD3(0, 0.17, -0.2), rotation: S.orient(SIMD3(0, -0.35, -1)))
        case "stars":
            for (a, b) in [(Float(0.3), Float(0.9)), (-0.4, 0.8), (1.9, 0.75), (2.6, 0.5), (3.4, 0.8), (4.2, 0.55), (-1.2, 0.5)] {
                let p = simd_normalize(SIMD3<Float>(sin(a) * cos(b - 0.6), sin(b), cos(a) * cos(b - 0.6)))
                head.add(S.octahedron(0.035), K.glow(0xFFE27A), at: SIMD3(p.x * (HA + 0.015), HY + p.y * (HB + 0.015), p.z * (HC + 0.015)),
                         rotation: S.orient(p), scale: SIMD3(1, 0.4, 1))
            }
            for s: Float in [-1, 1] { head.add(S.sphere(0.075, 14, 10), K.plush(hood.main), at: SIMD3(s * 0.2, HY + 0.2, 0)) }
        case "panda":
            for s: Float in [-1, 1] {
                head.add(S.cone(0.08, 0.14, 4), K.plush(hood.dark), at: SIMD3(s * 0.16, HY + 0.23, 0), rotation: S.euler(0, .pi / 4, -s * 0.35), scale: SIMD3(1, 1, 0.5))
                head.add(S.sphere(0.05, 14, 10), K.plush(0x2E2D33), at: SIMD3(s * 0.075, HY, fz + 0.06), rotation: S.rotationZ(s * 0.5), scale: SIMD3(0.9, 1.2, 0.35))
            }
        case "fox":
            for s: Float in [-1, 1] {
                head.add(S.cone(0.09, 0.2, 4), K.plush(hood.main), at: SIMD3(s * 0.15, HY + 0.27, 0), rotation: S.euler(0, .pi / 4, -s * 0.3), scale: SIMD3(1, 1, 0.45))
            }
            body.add(S.sphere(0.1, 14, 10), K.plush(hood.main), at: SIMD3(0.05, 0.2, -0.24), rotation: S.orient(SIMD3(0.3, -0.2, -1)), scale: SIMD3(1, 2.3, 1))
        default: break
        }
    }

    private func addEars(head: IslandMeshBuilder, fur: K, furD: K, sp: String) {
        let inner = K.plush(look.inner ?? look.muzzle ?? 0xF6C6DA)
        for s: Float in [-1, 1] {
            switch sp {
            case "cat", "bat", "raccoon":
                let h: Float = ["cat": 0.15, "bat": 0.22, "raccoon": 0.12][sp]!, r: Float = ["cat": 0.08, "bat": 0.12, "raccoon": 0.08][sp]!
                let g = S.translation(s * 0.16, HY + 0.18, -0.02) * S.rotationZ(-s * (sp == "bat" ? 0.6 : 0.32))
                head.add(S.cone(r, h, 4), sp == "raccoon" ? K.plush(look.mask ?? 0x5E6670) : fur, at: SIMD3(0, h / 2, 0), rotation: S.rotationY(.pi / 4), scale: SIMD3(1, 1, 0.45), parent: g)
                head.add(S.cone(r * 0.55, h * 0.65, 4), inner, at: SIMD3(0, h * 0.4, 0.02), rotation: S.rotationY(.pi / 4), scale: SIMD3(1, 1, 0.3), parent: g)
            case "rabbit":
                let g = S.translation(s * 0.085, HY + 0.2, -0.02) * S.rotationZ(-s * 0.14)
                head.add(S.capsule(0.048, 0.22, 12, 4), fur, at: SIMD3(0, 0.13, 0), scale: SIMD3(1, 1, 0.55), parent: g)
                head.add(S.capsule(0.026, 0.17, 10, 4), inner, at: SIMD3(0, 0.13, 0.022), scale: SIMD3(1, 1, 0.3), parent: g)
            case "bear", "hamster":
                let r: Float = sp == "bear" ? 0.07 : 0.06
                head.add(S.sphere(r, 14, 10), fur, at: SIMD3(s * 0.19, HY + 0.17, -0.02), scale: SIMD3(1, 1, 0.6))
                head.add(S.sphere(r * 0.55, 12, 8), inner, at: SIMD3(s * 0.19, HY + 0.17, 0.015), scale: SIMD3(1, 1, 0.4))
            case "owl":
                head.add(S.cone(0.045, 0.1, 6), furD, at: SIMD3(s * 0.17, HY + 0.22, 0), rotation: S.rotationZ(-s * 0.5))
            default: break
            }
        }
    }

    private func addHat(head: IslandMeshBuilder) {
        switch look.hat {
        case "explorer", "straw":
            let straw = look.hat == "straw"
            let hm = K.plush(straw ? 0xEED38E : 0xC6A46A)
            let brim: Float = straw ? 0.36 : 0.32
            head.add(S.cylinder(brim, brim, 0.018, 36), hm, at: SIMD3(0, HY + 0.2, 0))
            head.add(S.sphere(0.2, 26, 12, thetaLength: .pi / 2), hm, at: SIMD3(0, HY + 0.2, 0), scale: SIMD3(1, 0.75, 1))
            head.add(S.cylinder(0.203, 0.203, 0.035, 36), K.toon(straw ? 0xE2574C : 0x6E5432), at: SIMD3(0, HY + 0.225, 0))
        case "hardhat":
            let y = K.toon(0xF4C430)
            head.add(S.sphere(0.27, 26, 12, thetaLength: .pi / 2), y, at: SIMD3(0, HY + 0.13, 0), scale: SIMD3(1, 0.75, 1))
            head.add(S.cylinder(0.33, 0.33, 0.02, 36), y, at: SIMD3(0, HY + 0.13, 0.03))
        case "chef":
            let w = K.plush(0xFFFFFF)
            head.add(S.cylinder(0.17, 0.18, 0.1, 28), w, at: SIMD3(0, HY + 0.22, 0))
            for p in [SIMD3<Float>(0, 0.35, 0), SIMD3(-0.08, 0.32, 0.03), SIMD3(0.08, 0.32, 0.03), SIMD3(0, 0.32, -0.08)] {
                head.add(S.sphere(0.11, 18, 12), w, at: SIMD3(p.x, HY + p.y, p.z))
            }
        case "sweatband":
            head.add(S.torus(0.27, 0.025, 8, 36), K.plush(0xFFFFFF), at: SIMD3(0, HY + 0.12, 0), rotation: S.rotationX(.pi / 2), scale: SIMD3(1.04, 0.96, 1))
        case "beanie":
            let b = K.plush(look.hatC ?? 0xE0574E)
            head.add(S.sphere(0.29, 26, 12, thetaLength: .pi / 2), b, at: SIMD3(0, HY + 0.07, 0), scale: SIMD3(1, 0.8, 1))
            head.add(S.torus(0.28, 0.03, 8, 36), b, at: SIMD3(0, HY + 0.08, 0), rotation: S.rotationX(.pi / 2))
            head.add(S.sphere(0.06, 12, 8), K.plush(0xFFFFFF), at: SIMD3(0, HY + 0.31, 0))
        default: break
        }
    }

    /// Catmull-Rom resample of the torso profile (three.js `SplineCurve.getPoints`).
    static func spline(_ pts: [SIMD2<Float>], _ n: Int) -> [SIMD2<Float>] {
        var out: [SIMD2<Float>] = []
        for k in 0...n {
            let t = Float(k) / Float(n) * Float(pts.count - 1)
            let i = min(pts.count - 2, Int(t)), u = t - Float(i)
            let p0 = pts[max(0, i - 1)], p1 = pts[i], p2 = pts[i + 1], p3 = pts[min(pts.count - 1, i + 2)]
            let u2 = u * u, u3 = u2 * u
            out.append(0.5 * ((2 * p1) + (-p0 + p2) * u + (2 * p0 - 5 * p1 + 4 * p2 - p3) * u2 + (-p0 + 3 * p1 - 3 * p2 + p3) * u3))
        }
        return out
    }
}
