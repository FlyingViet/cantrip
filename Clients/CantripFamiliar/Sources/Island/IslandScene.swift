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
    var isPip: Bool { agentID == nil }
}

/// A walker's routine state.
private enum WalkerMode: Equatable {
    case idle(until: TimeInterval)
    case walking
    case goingIndoors
    case indoors
    case waving(started: TimeInterval)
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

    var isMoving: Bool {
        switch mode {
        case .walking, .goingIndoors: return true
        case .waving: return true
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

    // Camera orbit (target + spherical offset); the mockup's framing is cam 17,16,23 → -0.5,0.5,-0.8.
    var cameraTarget = SIMD3<Float>(-0.5, 0.5, -0.8)
    var cameraYaw: Float = atan2(17.5, 23.8)
    var cameraPitch: Float = atan2(15.5, (17.5 * 17.5 + 23.8 * 23.8).squareRoot())
    var cameraZoom: Float = 1
    let fovY: Float = 32
    private(set) var viewSize = CGSize(width: 1, height: 1)

    /// Places villagers wander between (plaza, meadow, beach edge).
    private let spots: [SIMD2<Float>] = [
        SIMD2(1.6, 1.2), SIMD2(-1.2, 1.7), SIMD2(1.9, -0.4), SIMD2(-2.2, -0.4), SIMD2(0.2, 2.2), SIMD2(1.0, -2.0),
        SIMD2(5.2, 0.8), SIMD2(4.6, -2.4), SIMD2(-5.0, 2.6), SIMD2(0.8, 6.0), SIMD2(-2.4, 5.4), SIMD2(-6.4, 4.4),
        SIMD2(6.0, 3.8), SIMD2(-4.6, -3.8), SIMD2(3.6, -6.0), SIMD2(-1.6, -6.6), SIMD2(7.6, -3.0), SIMD2(-8.0, -0.6),
    ]

    init(date: Date, place: IslandPlace) throws {
        renderer = try RealityRenderer()
        world = IslandWorld(month: Calendar.current.component(.month, from: date))
        sunState = IslandSky.state(at: date, place: place)
        anchor.addChild(world.root)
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
        updateCamera()
    }

    // MARK: residents

    func setResidents(_ residents: [IslandResident]) {
        let current = walkers.map(\.resident)
        guard current != residents else { return }
        let keep = Dictionary(uniqueKeysWithValues: walkers.map { ($0.resident.id, $0) })
        for w in walkers where !residents.contains(where: { $0 == w.resident }) { w.rig.root.removeFromParent() }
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
            let w = Walker(resident: r, rig: rig, position: start, home: IslandWorld.lighthouseDoor, seed: seed)
            w.heading = Float(i) * 0.7
            w.mode = .idle(until: clock + Double(w.random() * 3))
            anchor.addChild(rig.root)
            next.append(w)
        }
        walkers = next
        place(all: true)
    }

    /// Where the bot's front door is; walkers go there at night.
    func setHome(_ door: SIMD2<Float>, for residentID: String) {
        walkers.first { $0.resident.id == residentID }?.home = door
    }

    var residentIDs: [String] { walkers.map(\.resident.id) }

    // MARK: time of day

    func setTime(_ date: Date, place: IslandPlace) {
        applySun(IslandSky.state(at: date, place: place), force: false)
    }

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
        if let img = IslandWorld.skyImage(p) { IslandTextures.update("sky", image: img) }
        renderer.cameraSettings.colorBackground = .color(UIColor(red: CGFloat(p.bottom.x), green: CGFloat(p.bottom.y), blue: CGFloat(p.bottom.z), alpha: 1).cgColor)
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
        var id: String
        var agentID: String?
        var name: String
        var point: CGPoint
        var visible: Bool
    }

    /// Screen anchors above each visible villager's head (for name tags and taps).
    func tagAnchors() -> [TagAnchor] {
        walkers.map { w in
            let h = IslandTerrain.height(w.position.x, w.position.y)
            let top = SIMD3(w.position.x, h + 0.12 + 1.02 * w.rig.scale, w.position.y)
            let pt = project(top)
            return TagAnchor(id: w.resident.id, agentID: w.resident.agentID, name: w.resident.name,
                             point: pt ?? .zero, visible: pt != nil && w.mode != .indoors)
        }
    }

    /// Nearest villager to a tap, within `radius` points of its body.
    func residentAt(_ point: CGPoint, radius: CGFloat = 46) -> IslandResident? {
        var best: (Walker, CGFloat)?
        for w in walkers where w.mode != .indoors {
            let h = IslandTerrain.height(w.position.x, w.position.y)
            guard let mid = project(SIMD3(w.position.x, h + 0.12 + 0.5 * w.rig.scale, w.position.y)) else { continue }
            let d = hypot(mid.x - point.x, mid.y - point.y)
            if d < radius, d < (best?.1 ?? .infinity) { best = (w, d) }
        }
        return best?.0.resident
    }

    /// Wave and face the camera (tap feedback).
    func greet(_ residentID: String) {
        guard let w = walkers.first(where: { $0.resident.id == residentID }), w.mode != .indoors else { return }
        w.route = []
        w.mode = .waving(started: clock)
        let toCam = SIMD2(cameraPosition.x, cameraPosition.z) - w.position
        w.heading = atan2(toCam.x, toCam.y)
    }

    // MARK: simulation

    /// True while anything on screen is changing (frames needed).
    var needsFrames: Bool { walkers.contains { $0.isMoving } }

    /// Seconds until the next scheduled change when nothing is moving (render loop can sleep).
    var secondsUntilNextEvent: TimeInterval {
        var soonest = TimeInterval(30)
        for w in walkers { if case .idle(let until) = w.mode { soonest = min(soonest, max(0, until - clock)) } }
        return soonest
    }

    /// Advance by dt seconds of wall time.
    func step(_ dt: TimeInterval) {
        clock += dt
        let night = isNight
        for w in walkers { stepWalker(w, dt: Float(dt), night: night) }
        place(all: false)
    }

    private func stepWalker(_ w: Walker, dt: Float, night: Bool) {
        let pipStaysOut = w.resident.isPip
        switch w.mode {
        case .indoors:
            if !night {
                // Morning: step out of the front door.
                w.rig.root.isEnabled = true
                w.position = w.home
                w.mode = .idle(until: clock + Double(w.random() * 4))
            }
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
            } else if clock >= until {
                let target: SIMD2<Float>
                if w.resident.isPip {
                    // Pip leads: strolls around the plaza and nearby lawn.
                    target = spots[Int(w.random() * 9) % 9]
                } else if w.random() < 0.3, let pip = walkers.first(where: { $0.resident.isPip }) {
                    target = pip.position + SIMD2(w.random() * 2.4 - 1.2, w.random() * 2.4 - 1.2)
                } else {
                    target = spots[Int(w.random() * Float(spots.count)) % spots.count]
                }
                w.route = route(from: w.position, to: target)
                w.mode = .walking
            }
        case .walking, .goingIndoors:
            if night && !pipStaysOut && w.mode == .walking {
                w.route = route(from: w.position, to: w.home)
                w.mode = .goingIndoors
            }
            guard let next = w.route.first else {
                if w.mode == .goingIndoors {
                    w.mode = .indoors
                    w.rig.root.isEnabled = false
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
        for w in walkers where all || w.isMoving || w.mode != .indoors {
            let h = IslandTerrain.height(w.position.x, w.position.y)
            w.rig.root.position = SIMD3(w.position.x, h + 0.12, w.position.y)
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
        for (c, r) in world.obstacles {
            let t = max(0, min(1, simd_dot(c - a, ab) / len2))
            let closest = a + ab * t
            if simd_distance(closest, c) < r + 0.25, simd_distance(b, c) > r, t < (best?.1 ?? 2) { best = ((c, r), t) }
        }
        return best?.0
    }
}
