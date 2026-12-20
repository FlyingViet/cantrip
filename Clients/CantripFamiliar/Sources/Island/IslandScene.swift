import Foundation
import Metal
import RealityKit
import simd
import UIKit

/// One villager on the island: a real bot (or Pip, whose `agentID` is nil = main Familiar chat).
struct IslandResident: Equatable, Identifiable, Sendable {
    var id: String               // agent ID, or "pip"
    var agentID: String?         // nil = Pip (main Familiar conversation)
    var name: String
    var look: IslandVillagerLook
    var preset: String? = nil    // cast role this bot's look came from (picks its building kind)
    var isPip: Bool { agentID == nil }
}

/// A walker's routine state.
private enum WalkerMode: Equatable {
    case idle(until: TimeInterval)
    case walking
    case goingIndoors
    case indoors
    case waving(started: TimeInterval)
    case enteringVenue(String)       // walking to a group chat's door
    case inVenue(String)             // inside while that chat is open
    case toFloor                     // Fest after dark: heading to the dance floor (Pip: the DJ booth)
    case dancing(since: TimeInterval)
    case toToy(IslandToy, Int)       // walking to a beach toy's slot
    case playing(IslandToy, Int, since: TimeInterval, until: TimeInterval)
}

@MainActor
private final class Walker {
    let resident: IslandResident
    let rig: IslandVillagerRig
    var position: SIMD2<Float>
    var heading: Float
    var route: [SIMD2<Float>] = []
    var mode: WalkerMode
    var phase: Float = 0
    var stride: Float = 0          // 0…1 blend between rest and walk cycle
    var lift: Float = 0            // extra height (bobbing in the swim ring sits lower)
    var home: SIMD2<Float>
    var rng: UInt64

    init(resident: IslandResident, rig: IslandVillagerRig, position: SIMD2<Float>, home: SIMD2<Float>, seed: UInt64) {
        self.resident = resident
        self.rig = rig
        self.position = position
        self.home = home
        self.heading = 0
        self.rng = seed | 1
        self.mode = .idle(until: 0)
    }

    func random() -> Float {
        rng ^= rng << 13; rng ^= rng >> 7; rng ^= rng << 17
        return Float(rng % 10_000) / 10_000
    }

    var isHidden: Bool {
        switch mode {
        case .indoors, .inVenue: return true
        default: return false
        }
    }

    var isDancing: Bool { if case .dancing = mode { return true } else { return false } }
    var isPlaying: Bool { if case .playing = mode { return true } else { return false } }

    var isMoving: Bool {
        switch mode {
        case .walking, .goingIndoors, .enteringVenue, .toFloor, .toToy: return true
        case .waving, .dancing, .playing: return true
        default: return stride > 0.001
        }
    }
}

/// RealityKit scene for the island, rendered on demand by `IslandRenderView`.
@MainActor
final class IslandScene {
    let renderer: RealityRenderer
    let world: IslandWorld
    private let anchor = Entity()
    private let camera = PerspectiveCamera()
    private let sun = DirectionalLight()
    private var walkers: [Walker] = []
    private var clock: TimeInterval = 0
    private(set) var sunState: IslandSunState
    private var lastEnvironmentPalette: IslandSkyPalette?

    // Group chats as buildings.
    private let venueRoot = Entity()
    private(set) var venues: [IslandVenue] = []
    private struct VenueBuild {
        var key: String
        var entity: Entity
        var sign: Float
        var lights: [Entity]     // glass and lamp holders in the world's day/night sets
        func remove() {
            entity.removeFromParent()
            for l in lights { l.removeFromParent() }
        }
    }
    private var venueBuilds: [String: VenueBuild] = [:]
    private var plots: [Int: Entity] = [:]
    private var openLots = 0
    private var venueObstacles: [(SIMD2<Float>, Float)] = []
    private var entering: (venueID: String, deadline: TimeInterval, done: () -> Void)?
    /// Who is at which beach toy.
    private(set) var beachPlay = IslandBeachPlay()
    private let month: Int
    private var level = 1
    private(set) var theme: IslandTheme
    /// 10 PM to 8 AM on the shown clock: the Fest's silent disco.
    private(set) var quiet = false

    // Inside a building (room + chat).
    private(set) var interior: IslandRoomInterior?
    private(set) var interiorVenueID: String?

    // Camera orbit (target + spherical offset); the mockup's framing is cam 17,16,23 → -0.5,0.5,-0.8.
    var cameraTarget = SIMD3<Float>(-0.5, 0.5, -0.8)
    var cameraYaw: Float = atan2(17.5, 23.8)
    var cameraPitch: Float = atan2(15.5, (17.5 * 17.5 + 23.8 * 23.8).squareRoot())
    var cameraZoom: Float = 1
    private(set) var fovY: Float = 32
    private(set) var viewSize = CGSize(width: 1, height: 1)

    /// Places villagers wander between (plaza, meadow, beach edge).
    private let spots: [SIMD2<Float>] = [
        SIMD2(1.6, 1.2), SIMD2(-1.2, 1.7), SIMD2(1.9, -0.4), SIMD2(-2.2, -0.4), SIMD2(0.2, 2.2), SIMD2(1.0, -2.0),
        SIMD2(5.2, 0.8), SIMD2(4.6, -2.4), SIMD2(-5.0, 2.6), SIMD2(0.8, 6.0), SIMD2(-2.4, 5.4), SIMD2(-6.4, 4.4),
        SIMD2(6.0, 3.8), SIMD2(-4.6, -3.8), SIMD2(3.6, -6.0), SIMD2(-1.6, -6.6), SIMD2(7.6, -3.0), SIMD2(-8.0, -0.6),
    ]

    init(date: Date, place: IslandPlace, theme: IslandTheme = .village) throws {
        renderer = try RealityRenderer()
        month = Calendar.current.component(.month, from: date)
        self.theme = theme
        world = IslandWorld(month: month, theme: theme)
        sunState = IslandSky.state(at: date, place: place)
        quiet = IslandTheme.isQuietHours(date)
        anchor.addChild(world.root)
        world.root.addChild(venueRoot)
        sun.light.intensity = 3000
        sun.shadow = DirectionalLightComponent.Shadow(maximumDistance: 46, depthBias: 2)
        anchor.addChild(sun)
        camera.camera.fieldOfViewInDegrees = fovY
        camera.camera.near = 0.5
        camera.camera.far = 700
        anchor.addChild(camera)
        renderer.entities.append(anchor)
        renderer.activeCamera = camera
        renderer.cameraSettings.antialiasing = .multisample4X
        renderer.cameraSettings.colorBackground = .color(UIColor(islandHex: 0x8FD0FF).cgColor)
        applySun(sunState, force: true)
        #if DEBUG
        if UserDefaults.standard.string(forKey: "FamiliarIslandCamera") == "meadow" {
            // QA recording framing: the lawn the players cross on the way to the beach.
            cameraTarget = SIMD3(-1.8, 0.9, 7.4)
            cameraZoom = 0.3
        }
        if UserDefaults.standard.string(forKey: "FamiliarIslandCamera") == "beach" {
            // QA recording framing: the lawn between the plaza and the beach toys, close up.
            let c = world.beach.tagPoint(.volleyball)
            cameraTarget = SIMD3(c.x - 0.8, 0.5, c.z - 1.0)
            cameraZoom = 0.5
        }
        #endif
        updateCamera()
    }

    #if DEBUG
    private var qaPlayStarted = false
    /// QA only (`-FamiliarIslandPlay YES`): send the bots to the toys right away for recordings.
    private func startQAPlay() {
        guard !qaPlayStarted, UserDefaults.standard.bool(forKey: "FamiliarIslandPlay"), !isNight else { return }
        let bots = walkers.filter { !$0.resident.isPip }
        guard !bots.isEmpty else { return }
        qaPlayStarted = true
        let toys: [IslandToy] = [.volleyball, .volleyball, .sandcastle, .swimRing]
        for (w, toy) in zip(bots, toys) { goPlay(w, toy, minutes: 10) }
    }
    #endif

    // MARK: residents

    func setResidents(_ residents: [IslandResident]) {
        let current = walkers.map(\.resident)
        guard current != residents else { return }
        let keep = Dictionary(uniqueKeysWithValues: walkers.map { ($0.resident.id, $0) })
        for w in walkers where !residents.contains(where: { $0 == w.resident }) {
            w.rig.root.removeFromParent()
            beachPlay.leave(w.resident.id)   // a rebuilt villager starts fresh
        }
        var next: [Walker] = []
        for (i, r) in residents.enumerated() {
            if let existing = keep[r.id], existing.resident == r {
                next.append(existing)
                continue
            }
            let rig = IslandVillagerRig(look: r.look, scale: r.isPip ? 1.75 : 1.55)
            if r.isPip { rig.restArm = (SIMD2(18, 10), SIMD2(18, 10)) }
            var seed: UInt64 = 1469598103934665603
            for b in r.id.utf8 { seed = (seed ^ UInt64(b)) &* 1099511628211 }
            let start = r.isPip ? SIMD2<Float>(1.0, 1.9) : spots[(i * 5 + 3) % spots.count] + SIMD2(Float(i % 3) * 0.4, Float(i % 2) * 0.4)
            let w = Walker(resident: r, rig: rig, position: start, home: world.pipHome, seed: seed)
            w.heading = Float(i) * 0.7
            w.mode = .idle(until: clock + Double(w.random() * 3))
            anchor.addChild(rig.root)
            next.append(w)
        }
        walkers = next
        assignHomes()
        place(all: true)
        #if DEBUG
        startQAPlay()
        #endif
    }

    /// Where the bot's front door is; walkers go there at night.
    func setHome(_ door: SIMD2<Float>, for residentID: String) {
        walkers.first { $0.resident.id == residentID }?.home = door
    }

    var residentIDs: [String] { walkers.map(\.resident.id) }

    // MARK: time of day

    func setTime(_ date: Date, place: IslandPlace) {
        quiet = IslandTheme.isQuietHours(date)
        applySun(IslandSky.state(at: date, place: place), force: false)
    }

    /// Switch art style; bots, buildings, level and progress stay the same.
    func setTheme(_ next: IslandTheme) {
        guard next != theme else { return }
        theme = next
        world.setTheme(next)
        let current = venues
        venues = []
        openLots = -1
        setVenues(current.map { var v = $0; v.theme = next; return v }, level: level)
        applySun(sunState, force: false)
    }

    /// Fest stage screen shows Pip's current name.
    func setPipName(_ name: String) { IslandFest.setStageTitle(name) }

    var isNight: Bool { sunState.palette.phase == .night }

    private func applySun(_ state: IslandSunState, force: Bool) {
        let phaseChanged = state.palette.phase != sunState.palette.phase
        sunState = state
        let p = state.palette
        sun.light.color = UIColor(red: CGFloat(p.sunColor.x), green: CGFloat(p.sunColor.y), blue: CGFloat(p.sunColor.z), alpha: 1)
        // Night keeps a dim cool "moonlight" so the island reads, matching the mockup.
        sun.light.intensity = p.phase == .night ? 1500 : 1500 * p.sunIntensity
        sun.look(at: .zero, from: state.lightDirection * 40, relativeTo: nil)
        let lights = p.phase.lightsOn
        world.lightsDay.isEnabled = !lights
        world.lightsNight.isEnabled = lights
        world.nightOnly.isEnabled = lights
        world.partyOnly.isEnabled = theme == .fest && lights && !quiet
        world.quietOnly.isEnabled = theme == .fest && lights && quiet
        if let img = IslandWorld.skyImage(p) { IslandTextures.update("sky", image: img) }
        renderer.cameraSettings.colorBackground = interior != nil ? .color(UIColor(islandHex: 0x3A2A1E).cgColor)
            : .color(UIColor(red: CGFloat(p.bottom.x), green: CGFloat(p.bottom.y), blue: CGFloat(p.bottom.z), alpha: 1).cgColor)
        if force || phaseChanged || lastEnvironmentPalette.map({ simd_distance($0.top, p.top) > 0.04 }) ?? true {
            lastEnvironmentPalette = p
            if let env = IslandScene.environmentImage(p), let resource = IslandScene.environment(env) {
                renderer.lighting.resource = resource
            }
        }
        renderer.lighting.intensityExponent = log2(max(0.2, p.ambient)) + (p.phase == .night ? 0.6 : 0)
    }

    private static func environment(_ image: CGImage) -> EnvironmentResource? {
        if #available(iOS 27.0, *) {
            return try? EnvironmentResource(equirectangular: image, options: .init(samplingQuality: .fast, specularCubeDimension: 32))
        }
        return try? EnvironmentResource(equirectangular: image, withName: nil)
    }

    /// Small equirect environment: sky above, warm grass bounce below.
    private static func environmentImage(_ p: IslandSkyPalette) -> CGImage? {
        let ground = p.phase == .night ? SIMD3<Float>(0.13, 0.19, 0.18) : SIMD3<Float>(0.62, 0.78, 0.5)
        return IslandTextures.image(width: 64, height: 32) { _, y in
            let t = Float(y) / 31
            if t < 0.5 {
                let k = t / 0.5
                return IslandColor.hex(k < 0.6 ? p.top + (p.mid - p.top) * (k / 0.6) : p.mid + (p.bottom - p.mid) * ((k - 0.6) / 0.4))
            }
            return IslandColor.hex(ground)
        }
    }

    // MARK: camera

    func resize(_ size: CGSize) {
        guard size.width > 0, size.height > 0 else { return }
        viewSize = size
        updateCamera()
    }

    /// Distance that fits ~31 units of island across the narrower dimension.
    private var cameraDistance: Float {
        let aspect = Float(viewSize.width / viewSize.height)
        let half = fovY * .pi / 360
        let hHalf = atan(tan(half) * aspect)
        // Portrait crops the beaches a little so villagers stay readable.
        let fitWidth: Float = aspect < 0.6 ? 18.5 : aspect < 1 ? 23 : 31, fitHeight: Float = 26
        let byWidth = (fitWidth / 2) / tan(hHalf), byHeight = (fitHeight / 2) / tan(half)
        return min(max(byWidth, byHeight * 0.92), 95) * cameraZoom
    }

    var cameraPosition: SIMD3<Float> {
        let d = cameraDistance
        return cameraTarget + SIMD3(sin(cameraYaw) * cos(cameraPitch), sin(cameraPitch), cos(cameraYaw) * cos(cameraPitch)) * d
    }

    func updateCamera() {
        if interior != nil {
            // room.js framing (cam 2.3,2.9,5.4 → -0.45,0.75,-0.35), pulled back for narrow panes.
            let target = SIMD3<Float>(-0.3, 0.8, -0.3)
            let offset = SIMD3<Float>(2.75, 2.15, 5.75)
            let aspect = Float(viewSize.width / viewSize.height)
            camera.look(at: target, from: target + offset * min(1.9, max(1, 1.3 / aspect)), relativeTo: nil)
            return
        }
        camera.look(at: cameraTarget, from: cameraPosition, relativeTo: nil)
    }

    /// Project a world point to view points (top-left origin). nil when behind the camera.
    func project(_ p: SIMD3<Float>) -> CGPoint? {
        let view = camera.transformMatrix(relativeTo: nil).inverse
        let v = view * SIMD4(p, 1)
        guard v.z < -0.1 else { return nil }
        let f = 1 / tan(fovY * .pi / 360)
        let aspect = Float(viewSize.width / viewSize.height)
        let ndcX = (f / aspect) * v.x / -v.z, ndcY = f * v.y / -v.z
        return CGPoint(x: CGFloat((ndcX + 1) / 2) * viewSize.width, y: CGFloat((1 - ndcY) / 2) * viewSize.height)
    }

    struct TagAnchor: Equatable {
        enum Kind: Equatable { case villager, venue, plot, seated, toy }
        var id: String
        var agentID: String?
        var name: String
        var point: CGPoint
        var visible: Bool
        var kind: Kind = .villager
        var detail: String? = nil
    }

    /// Screen anchors for name tags and taps: villagers and buildings on the island, or the
    /// members around the table when a building is open.
    func tagAnchors() -> [TagAnchor] {
        if let interior {
            return interior.headAnchors.map { a in
                let pt = project(a.point)
                return TagAnchor(id: a.resident.id, agentID: a.resident.agentID, name: a.resident.name,
                                 point: pt ?? .zero, visible: pt != nil, kind: .seated)
            }
        }
        return villagerAnchors() + venueAnchors() + toyAnchors()
    }

    private func villagerAnchors() -> [TagAnchor] {
        walkers.map { w in
            let h = IslandTerrain.height(w.position.x, w.position.y)
            let top = SIMD3(w.position.x, h + 0.12 + 1.02 * w.rig.scale, w.position.y)
            let pt = project(top)
            return TagAnchor(id: w.resident.id, agentID: w.resident.agentID, name: w.resident.name,
                             point: pt ?? .zero, visible: pt != nil && !w.isHidden)
        }
    }

    /// Building under a tap (its walls, roughly), when no villager is closer.
    func venueAt(_ point: CGPoint, radius: CGFloat = 60) -> String? {
        guard interior == nil else { return nil }
        var best: (String, CGFloat)?
        for v in venues {
            let site = IslandTown.lots[v.lot].site
            guard let mid = project(SIMD3(site.x, IslandTerrain.height(site.x, site.y) + 1.2, site.y)) else { continue }
            let d = hypot(mid.x - point.x, mid.y - point.y)
            if d < radius, d < (best?.1 ?? .infinity) { best = (v.id, d) }
        }
        return best?.0
    }

    /// Nearest villager to a tap, within `radius` points of its body.
    func residentAt(_ point: CGPoint, radius: CGFloat = 46) -> IslandResident? {
        var best: (Walker, CGFloat)?
        for w in walkers where !w.isHidden {
            let h = IslandTerrain.height(w.position.x, w.position.y)
            guard let mid = project(SIMD3(w.position.x, h + 0.12 + 0.5 * w.rig.scale, w.position.y)) else { continue }
            let d = hypot(mid.x - point.x, mid.y - point.y)
            if d < radius, d < (best?.1 ?? .infinity) { best = (w, d) }
        }
        return best?.0.resident
    }

    /// Wave and face the camera (tap feedback).
    func greet(_ residentID: String) {
        guard let w = walkers.first(where: { $0.resident.id == residentID }), !w.isHidden else { return }
        w.route = []
        w.mode = .waving(started: clock)
        let toCam = SIMD2(cameraPosition.x, cameraPosition.z) - w.position
        w.heading = atan2(toCam.x, toCam.y)
    }

    // MARK: simulation

    /// True while anything on screen is changing (frames needed).
    var needsFrames: Bool {
        if let interior { return interior.isAnimating }
        return walkers.contains { $0.isMoving } || (world.grass?.isSettling ?? false) || world.beach.isMoving
    }

    /// QA only (`-FamiliarIslandHold YES`): nobody starts a stroll, to measure the island's true idle cost.
    static let holdStill: Bool = {
        #if DEBUG
        return UserDefaults.standard.bool(forKey: "FamiliarIslandHold")
        #else
        return false
        #endif
    }()

    /// Only dancing (no one walking or gesturing): the render loop can drop to a lower frame rate.
    var ambientOnly: Bool {
        interior == nil && !(world.grass?.isSettling ?? false) && walkers.allSatisfy { !$0.isMoving || $0.isDancing || $0.isPlaying }
    }

    /// Seconds until the next scheduled change when nothing is moving (render loop can sleep).
    var secondsUntilNextEvent: TimeInterval {
        var soonest = TimeInterval(30)
        if Self.holdStill { return soonest }
        for w in walkers { if case .idle(let until) = w.mode { soonest = min(soonest, max(0, until - clock)) } }
        return soonest
    }

    /// Advance by dt seconds of wall time.
    func step(_ dt: TimeInterval) {
        clock += dt
        if let interior {
            interior.step(clock: clock)
            return
        }
        let night = isNight
        for w in walkers { stepWalker(w, dt: Float(dt), night: night) }
        world.beach.update(clock: clock, volleyers: walkers.compactMap { w in
            if case .playing(.volleyball, let slot, _, _) = w.mode { return slot } else { return nil }
        })
        for w in walkers { if case .playing(let toy, let slot, let since, _) = w.mode { animatePlay(w, toy, slot, since: since) } }
        world.grass?.update(time: Float(clock), actors: walkers.filter { !$0.isHidden }.map {
            IslandGrassTrail.Actor(id: $0.resident.id, position: $0.position, moving: $0.stride > 0.05)
        })
        if world.partyOnly.isEnabled, let lasers = world.lasers {
            let site = IslandWorld.lighthouseSite
            lasers.orientation = simd_quatf(angle: atan2(-site.x, -site.y) + sin(Float(clock) * 0.5) * 0.35, axis: SIMD3(0, 1, 0))
        }
        place(all: false)
        if let e = entering {
            let inside = walkers.filter { w in if case .inVenue(e.venueID) = w.mode { return true } else { return false } }
            let going = walkers.contains { w in if case .enteringVenue(e.venueID) = w.mode { return true } else { return false } }
            if (!going && !inside.isEmpty) || clock >= e.deadline {
                entering = nil
                e.done()
            }
        }
    }

    /// Where each villager dances on the Fest floor (Pip spins at the stage front).
    private func danceSpot(_ w: Walker) -> SIMD2<Float> {
        if w.resident.isPip { return IslandWorld.stageFront }
        let i = Float(walkers.firstIndex { $0 === w } ?? 0)
        let a = i * 2.4, r = 1.3 + Float(Int(i) % 3) * 0.6
        return SIMD2(cos(a) * r, sin(a) * r)
    }

    private func stepWalker(_ w: Walker, dt: Float, night: Bool) {
        let pipStaysOut = w.resident.isPip
        let party = theme == .fest && night
        switch w.mode {
        case .toToy, .playing:
            if night { stopPlaying(w) }   // toys rest after dark; the ball stays where it was left
        default: break
        }
        if party, case .idle = w.mode {
            // Fest after dark: everyone heads to the floor.
            w.route = route(from: w.position, to: danceSpot(w))
            w.mode = .toFloor
        } else if party, w.mode == .walking || w.mode == .goingIndoors {
            w.route = route(from: w.position, to: danceSpot(w))
            w.mode = .toFloor
        }
        switch w.mode {
        case .inVenue:
            return
        case .dancing(let since):
            guard party else {
                w.rig.setHeadphones(false)
                w.rig.pose(arms: w.rig.restArm, legs: (0, 0))
                w.mode = .idle(until: clock + Double(w.random() * 3))
                return
            }
            w.rig.setHeadphones(quiet)
            w.rig.dance(Float(clock - since), style: Int(w.rng % 3))
            return
        case .indoors:
            if party {
                w.rig.root.isEnabled = true
                w.position = w.home
                w.route = route(from: w.position, to: danceSpot(w))
                w.mode = .toFloor
                return
            }
            if !night {
                // Morning: step out of the front door.
                w.rig.root.isEnabled = true
                w.position = w.home
                w.mode = .idle(until: clock + Double(w.random() * 4))
            }
            return
        case .playing(_, _, _, let until):
            if clock >= until { stopPlaying(w) }
            return
        case .waving(let started):
            let t = Float(clock - started)
            w.rig.wave(t)
            w.stride = 0
            if t > 1.6 { w.rig.pose(arms: w.rig.restArm, legs: (0, 0)); w.mode = .idle(until: clock + 2) }
            return
        case .idle(let until):
            w.stride = max(0, w.stride - dt * 4)
            w.rig.walk(phase: w.phase, amount: w.stride)
            if night && !pipStaysOut {
                w.route = route(from: w.position, to: w.home)
                w.mode = .goingIndoors
            } else if clock >= until && !Self.holdStill {
                let target: SIMD2<Float>
                if w.resident.isPip {
                    // Pip leads: strolls around the plaza and nearby lawn.
                    target = spots[Int(w.random() * 9) % 9]
                } else if w.random() < 0.2, let toy = IslandToy.allCases.first(where: { beachPlay.freeSlot($0) != nil && w.random() < 0.6 }) {
                    // Wander down to the beach and play for a while.
                    goPlay(w, toy, minutes: Double(0.4 + w.random() * 0.3))
                    return
                } else if w.random() < 0.3, let pip = walkers.first(where: { $0.resident.isPip }) {
                    target = pip.position + SIMD2(w.random() * 2.4 - 1.2, w.random() * 2.4 - 1.2)
                } else {
                    target = spots[Int(w.random() * Float(spots.count)) % spots.count]
                }
                w.route = route(from: w.position, to: target)
                w.mode = .walking
            }
        case .walking, .goingIndoors, .enteringVenue, .toFloor, .toToy:
            if w.mode == .toFloor && !party {
                w.mode = .idle(until: clock)
                return
            }
            if night && !pipStaysOut && w.mode == .walking {
                w.route = route(from: w.position, to: w.home)
                w.mode = .goingIndoors
            }
            guard let next = w.route.first else {
                if case .enteringVenue(let id) = w.mode {
                    w.mode = .inVenue(id)
                    w.rig.root.isEnabled = false
                } else if w.mode == .goingIndoors {
                    w.mode = .indoors
                    w.rig.root.isEnabled = false
                } else if case .toToy(let toy, let slot) = w.mode {
                    w.heading = world.beach.heading(toy, slot: slot)
                    let minutes = playMinutes[w.resident.id] ?? 0.6
                    w.mode = .playing(toy, slot, since: clock, until: clock + minutes * 60)
                    w.stride = 0
                } else if w.mode == .toFloor {
                    // Face the floor's centre (Pip faces the crowd) and start dancing.
                    let to = w.resident.isPip ? -IslandWorld.lighthouseSite : -w.position
                    w.heading = atan2(to.x, to.y)
                    w.mode = .dancing(since: clock)
                } else {
                    w.mode = .idle(until: clock + Double(4 + w.random() * 9))
                }
                return
            }
            let d = next - w.position, dist = simd_length(d)
            let speed: Float = w.resident.isPip ? 0.95 : 1.05
            if dist < 0.08 {
                w.route.removeFirst()
            } else {
                let dir = d / dist
                w.position += dir * min(dist, speed * dt)
                let want = atan2(dir.x, dir.y)
                var delta = want - w.heading
                while delta > .pi { delta -= 2 * .pi }
                while delta < -.pi { delta += 2 * .pi }
                w.heading += delta * min(1, dt * 8)
            }
            w.stride = min(1, w.stride + dt * 4)
            w.phase += dt * speed * 7.5
            w.rig.walk(phase: w.phase, amount: w.stride)
        }
    }

    private func place(all: Bool) {
        for w in walkers where all || w.isMoving || !w.isHidden {
            let h = IslandTerrain.height(w.position.x, w.position.y)
            w.rig.root.position = SIMD3(w.position.x, h + 0.12 + w.lift, w.position.y)
            w.rig.root.orientation = simd_quatf(angle: w.heading, axis: SIMD3(0, 1, 0))
        }
    }

    /// Straight line with a detour around any obstacle it would cross.
    private func route(from a: SIMD2<Float>, to b: SIMD2<Float>) -> [SIMD2<Float>] {
        var points = [b]
        var current = a
        for _ in 0..<4 {
            guard let target = points.first else { break }
            guard let hit = firstObstacle(from: current, to: target) else { break }
            let (c, r) = hit
            let dir = simd_normalize(target - current)
            let side = SIMD2(-dir.y, dir.x)
            let rel = c - current
            let sign: Float = simd_dot(rel, side) > 0 ? -1 : 1
            let detour = c + side * sign * (r + 0.45) - dir * 0.1
            points.insert(detour, at: 0)
            current = detour
        }
        return points
    }

    private func firstObstacle(from a: SIMD2<Float>, to b: SIMD2<Float>) -> (SIMD2<Float>, Float)? {
        let ab = b - a, len2 = simd_length_squared(ab)
        guard len2 > 1e-4 else { return nil }
        var best: ((SIMD2<Float>, Float), Float)?
        for (c, r) in world.obstacles + venueObstacles {
            let t = max(0, min(1, simd_dot(c - a, ab) / len2))
            let closest = a + ab * t
            if simd_distance(closest, c) < r + 0.25, simd_distance(b, c) > r, t < (best?.1 ?? 2) { best = ((c, r), t) }
        }
        return best?.0
    }

    // MARK: group chats as buildings

    /// Show each real group chat as a building, plus open lots up to the island level.
    func setVenues(_ next: [IslandVenue], level: Int) {
        self.level = level
        let lots = IslandTown.openLots(level: level)
        guard next != venues || lots != openLots else { return }
        venues = next
        openLots = lots
        let december = month == 12
        let live = Set(next.map(\.id))
        for (id, build) in venueBuilds where !live.contains(id) { build.remove(); venueBuilds[id] = nil }
        venueObstacles = []
        for v in next {
            let key = "\(v.kind.rawValue)-\(v.isBuilt)-\(v.lot)-\(theme.rawValue)"
            let site = IslandTown.lots[v.lot].site
            venueObstacles.append((site, 1.9))
            if venueBuilds[v.id]?.key == key { continue }
            venueBuilds[v.id]?.remove()
            let parts = !v.isBuilt ? IslandBuildings.site()
                : theme == .fest ? IslandFestBuildings.building(v.kind)
                : IslandBuildings.building(v.kind, name: v.id, december: december)
            let e = Entity()
            e.addChild(parts.body)
            var lights = [placed(parts.dayGlass, lot: v.lot), placed(parts.nightGlass, lot: v.lot)]
            world.lightsDay.addChild(lights[0])
            world.lightsNight.addChild(lights[1])
            if let light = parts.nightLight {
                lights.append(placed(light, lot: v.lot))
                world.nightOnly.addChild(lights[2])
            }
            placeOnLot(e, lot: v.lot)
            venueRoot.addChild(e)
            venueBuilds[v.id] = VenueBuild(key: key, entity: e, sign: parts.signHeight, lights: lights)
        }
        // Open lots waiting for the next group chat.
        let taken = Set(next.map(\.lot))
        for (lot, e) in plots where taken.contains(lot) || lot >= lots { e.removeFromParent(); plots[lot] = nil }
        for lot in 0..<lots where !taken.contains(lot) && plots[lot] == nil {
            let e = Entity()
            e.addChild(IslandBuildings.plot().body)
            placeOnLot(e, lot: lot)
            venueRoot.addChild(e)
            plots[lot] = e
        }
        world.setTrails([IslandTrail(from: IslandWorld.lighthouseSite * 0.25, to: world.pipHome)]
            + next.map { IslandTrail(from: IslandTown.lots[$0.lot].site * 0.3, to: IslandTown.door(lot: $0.lot)) })
        world.clearGrass(lots: next.map { (IslandTown.lots[$0.lot].site, Float(1.9)) }
            + plots.keys.map { (IslandTown.lots[$0].site, Float(1.3)) })
        assignHomes()
    }

    private func placeOnLot(_ e: Entity, lot: Int) {
        let site = IslandTown.lots[lot].site
        e.position = SIMD3(site.x, IslandTerrain.height(site.x, site.y) - 0.02, site.y)
        e.orientation = simd_quatf(angle: atan2(-site.x, -site.y), axis: SIMD3(0, 1, 0))
    }

    /// Glass and lights live in the day/night sets, so they need the lot transform themselves.
    private func placed(_ part: Entity, lot: Int) -> Entity {
        let holder = Entity()
        placeOnLot(holder, lot: lot)
        holder.addChild(part)
        return holder
    }

    /// Bots sleep in the first built group-chat building they belong to; otherwise the lighthouse.
    private func assignHomes() {
        for w in walkers {
            guard let id = w.resident.agentID,
                  let v = venues.first(where: { $0.isBuilt && $0.memberAgentIDs.contains(id) }) else {
                w.home = world.pipHome
                continue
            }
            w.home = IslandTown.door(lot: v.lot)
        }
    }

    private func venueAnchors() -> [TagAnchor] {
        var out: [TagAnchor] = venues.map { v in
            let site = IslandTown.lots[v.lot].site
            let top = SIMD3(site.x, IslandTerrain.height(site.x, site.y) + (venueBuilds[v.id]?.sign ?? 3.3), site.y)
            let pt = project(top)
            let people = v.memberCount == 1 ? "1 member" : "\(v.memberCount) members"
            var detail = v.isBuilt ? "\(v.roomName) · \(people)" : "\(v.roomName) · \(people) · \(v.percentBuilt)% built"
            if theme == .fest && quiet && isNight { detail += " · 💤" }
            return TagAnchor(id: "venue.\(v.id)", agentID: nil, name: v.name, point: pt ?? .zero, visible: pt != nil,
                             kind: .venue, detail: detail)
        }
        for lot in plots.keys.sorted() {
            let site = IslandTown.lots[lot].site
            let pt = project(SIMD3(site.x, IslandTerrain.height(site.x, site.y) + 1.1, site.y))
            out.append(TagAnchor(id: "plot.\(lot)", agentID: nil, name: "Open plot", point: pt ?? .zero, visible: pt != nil,
                                 kind: .plot, detail: theme == .fest ? "Your next group chat gets a stage here" : "Your next group chat builds here"))
        }
        return out
    }

    /// Members (and Pip) walk to the building's door and go in; `done` runs once they are inside
    /// (or after a few seconds if someone is far away).
    func enterVenue(_ venueID: String, done: @escaping () -> Void) {
        guard let v = venues.first(where: { $0.id == venueID }) else { done(); return }
        let door = IslandTown.door(lot: v.lot)
        var anyone = false
        for w in walkers where w.resident.isPip || (w.resident.agentID.map { v.memberAgentIDs.contains($0) } ?? false) {
            guard !w.isHidden else { continue }
            w.route = route(from: w.position, to: door)
            w.mode = .enteringVenue(venueID)
            anyone = true
        }
        guard anyone else { done(); return }
        entering = (venueID, clock + 4.5, done)
    }

    /// Open the room: the island is hidden and the camera looks into the building.
    func showInterior(of venue: IslandVenue, members: [IslandResident]) {
        if interiorVenueID != venue.id || interior?.kind != venue.kind {
            interior?.root.removeFromParent()
            let room = IslandRoomInterior(kind: venue.kind)
            interior = room
            interiorVenueID = venue.id
            anchor.addChild(room.root)
        }
        interior?.setMembers(members)
        world.root.isEnabled = false
        for w in walkers { w.rig.root.isEnabled = false }
        fovY = 44
        camera.camera.fieldOfViewInDegrees = fovY
        renderer.cameraSettings.colorBackground = .color(UIColor(islandHex: 0x3A2A1E).cgColor)
        updateCamera()
    }

    /// Back to the island: members step out of the door they went in.
    func leaveInterior() {
        guard let interior else { return }
        interior.root.removeFromParent()
        self.interior = nil
        interiorVenueID = nil
        world.root.isEnabled = true
        for w in walkers {
            if case .inVenue(let id) = w.mode {
                if let v = venues.first(where: { $0.id == id }) { w.position = IslandTown.door(lot: v.lot) }
                w.mode = .idle(until: clock + Double(w.random() * 3))
            }
            w.rig.root.isEnabled = !w.isHidden
        }
        fovY = 32
        camera.camera.fieldOfViewInDegrees = fovY
        applySun(sunState, force: true)
        place(all: true)
        updateCamera()
    }

    /// A member just posted in the open chat.
    func memberSpoke(_ residentID: String) { interior?.talk(residentID, now: clock) }

    // MARK: beach toys

    enum InviteResult: Equatable {
        case onTheWay(name: String)
        case dark                       // toys rest after dusk
        case unavailable(name: String)  // inside a building or asleep
        case unknown
    }

    private var playMinutes: [String: Double] = [:]

    /// Drag-and-drop invite: the bot drops what it's doing and heads to the toy.
    func invite(_ residentID: String, to toy: IslandToy) -> InviteResult {
        guard interior == nil, let w = walkers.first(where: { $0.resident.id == residentID }) else { return .unknown }
        if isNight { return .dark }
        switch w.mode {
        case .indoors, .inVenue, .enteringVenue, .goingIndoors: return .unavailable(name: w.resident.name)
        default: break
        }
        goPlay(w, toy, minutes: 0.75)
        return .onTheWay(name: w.resident.name)
    }

    private func goPlay(_ w: Walker, _ toy: IslandToy, minutes: Double) {
        let seat = beachPlay.invite(w.resident.id, to: toy)
        if let bumped = seat.bumped, let other = walkers.first(where: { $0.resident.id == bumped }) {
            release(other)
        }
        rest(w)
        playMinutes[w.resident.id] = minutes
        w.route = route(from: w.position, to: world.beach.spot(toy, slot: seat.slot))
        w.mode = .toToy(toy, seat.slot)
    }

    private func stopPlaying(_ w: Walker) {
        beachPlay.leave(w.resident.id)
        release(w)
    }

    /// Back to strolling (the toy's slot is already free).
    private func release(_ w: Walker) {
        rest(w)
        w.mode = .idle(until: clock + Double(1 + w.random() * 3))
    }

    private func rest(_ w: Walker) {
        w.lift = 0
        w.rig.walk(phase: 0, amount: 0)
    }

    private func animatePlay(_ w: Walker, _ toy: IslandToy, _ slot: Int, since: TimeInterval) {
        let t = Float(clock - since)
        switch toy {
        case .volleyball:
            w.rig.bump(world.beach.hit(slot: slot, clock: clock))
        case .sandcastle:
            w.rig.pat(t)
        case .swimRing:
            // Sit in the ring: the sea hides everything below the waist.
            let ground = IslandTerrain.height(w.position.x, w.position.y)
            w.lift = (0.03 + world.beach.ringBob - 0.32) - (ground + 0.12)
            w.rig.paddle(t)
        }
    }

    /// Tags over the toys (hidden while off screen), saying who is playing right now.
    private func toyAnchors() -> [TagAnchor] {
        let names = Dictionary(uniqueKeysWithValues: walkers.map { ($0.resident.id, $0.resident.name) })
        let bounds = CGRect(origin: .zero, size: viewSize).insetBy(dx: -4, dy: -4)
        return IslandToy.allCases.map { toy in
            let pt = project(world.beach.tagPoint(toy))
            let players = beachPlay.players(toy).compactMap { names[$0] }
            return TagAnchor(id: "toy.\(toy.rawValue)", agentID: nil, name: "\(toy.emoji) \(toy.title)", point: pt ?? .zero,
                             visible: pt.map { bounds.contains($0) } ?? false, kind: .toy,
                             detail: IslandBeachPlay.detail(toy, names: players, night: isNight))
        }
    }

    /// Visible villagers that could be invited (VoiceOver's "Invite … to play" actions).
    var invitableResidents: [IslandResident] { walkers.filter { !$0.isHidden }.map(\.resident) }
}
