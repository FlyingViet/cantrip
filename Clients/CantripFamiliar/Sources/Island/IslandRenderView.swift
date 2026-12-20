import Metal
import os
import QuartzCore
import RealityKit
import SwiftUI
import UIKit

/// Frame accounting for the island's CPU budget. Frames are only drawn while the island is on
/// screen, the app is active and something moves; `framesWhilePaused` must stay 0.
@MainActor
final class IslandFrameMeter {
    static let shared = IslandFrameMeter()
    static let log = Logger(subsystem: Bundle.main.bundleIdentifier ?? "Familiar", category: "island")

    private(set) var totalFrames = 0
    private(set) var framesWhilePaused = 0
    private var pausedAt: CFTimeInterval?
    private var pausedFrameMark = 0
    private var windowStart = CACurrentMediaTime()
    private var windowFrames = 0
    var isPaused = true

    func frameRendered() {
        totalFrames += 1
        windowFrames += 1
        if isPaused { framesWhilePaused += 1 }
        let now = CACurrentMediaTime()
        if now - windowStart >= 5 {
            let fps = Double(windowFrames) / (now - windowStart)
            Self.log.info("island frames total=\(self.totalFrames, privacy: .public) fps5s=\(fps, format: .fixed(precision: 1), privacy: .public) whilePaused=\(self.framesWhilePaused, privacy: .public)")
            windowStart = now
            windowFrames = 0
        }
    }

    func pause(reason: String) {
        guard !isPaused else { return }
        isPaused = true
        pausedAt = CACurrentMediaTime()
        pausedFrameMark = totalFrames
        Self.log.info("island paused reason=\(reason, privacy: .public) frames total=\(self.totalFrames, privacy: .public)")
    }

    func resume(reason: String) {
        guard isPaused else { return }
        isPaused = false
        let hidden = pausedAt.map { CACurrentMediaTime() - $0 } ?? 0
        Self.log.info("island resumed reason=\(reason, privacy: .public) after=\(hidden, format: .fixed(precision: 1), privacy: .public)s framesWhilePaused=\(self.totalFrames - self.pausedFrameMark, privacy: .public) total=\(self.totalFrames, privacy: .public)")
        windowStart = CACurrentMediaTime()
        windowFrames = 0
    }
}

/// Keeps the built scene alive across tab switches so returning to the island is instant.
@MainActor
final class IslandSceneHolder {
    static let shared = IslandSceneHolder()
    private(set) var scene: IslandScene?
    let location = IslandLocationProvider()

    func scene(date: Date) -> IslandScene? {
        if let scene { return scene }
        scene = try? IslandScene(date: date, place: location.place)
        return scene
    }

    func purge() {
        scene = nil
        IslandMaterials.purge()
    }
}

private final class DrawableBox: @unchecked Sendable {
    let drawable: CAMetalDrawable
    init(_ d: CAMetalDrawable) { drawable = d }
}

/// UIKit host: Metal layer + display link + name tags. Renders on demand only.
final class IslandRenderUIView: UIView {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    var scene: IslandScene? { didSet { if oldValue !== scene { requestFrames() } } }
    var onSelect: ((IslandResident, Bool) -> Void)?
    var hostVisible = false { didSet { updateRunning(reason: hostVisible ? "shown" : "hidden") } }
    var clockOverride: Date?

    private var link: CADisplayLink?
    private var lastTime: CFTimeInterval = 0
    private var inFlight = 0
    private var appActive = UIApplication.shared.applicationState != .background
    private var wakeTimer: Timer?
    private var tags: [String: UIButton] = [:]
    private var lastSunMinute = -1
    private var needsOneFrame = true
    private let meter = IslandFrameMeter.shared

    override init(frame: CGRect) {
        super.init(frame: frame)
        metalLayer.device = MTLCreateSystemDefaultDevice()
        metalLayer.pixelFormat = .bgra8Unorm_srgb
        metalLayer.framebufferOnly = false
        metalLayer.isOpaque = true
        backgroundColor = UIColor(islandHex: 0x8FD0FF)
        isMultipleTouchEnabled = true
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(appBackground), name: UIApplication.didEnterBackgroundNotification, object: nil)
        nc.addObserver(self, selector: #selector(appBackground), name: UIApplication.willResignActiveNotification, object: nil)
        nc.addObserver(self, selector: #selector(appForeground), name: UIApplication.didBecomeActiveNotification, object: nil)
        addGestureRecognizer(UITapGestureRecognizer(target: self, action: #selector(tapped(_:))))
        let press = UILongPressGestureRecognizer(target: self, action: #selector(pressed(_:)))
        press.minimumPressDuration = 0.45
        addGestureRecognizer(press)
        addGestureRecognizer(UIPanGestureRecognizer(target: self, action: #selector(panned(_:))))
        addGestureRecognizer(UIPinchGestureRecognizer(target: self, action: #selector(pinched(_:))))
        accessibilityIdentifier = "island.scene"
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    deinit { NotificationCenter.default.removeObserver(self) }

    override func didMoveToWindow() {
        super.didMoveToWindow()
        updateRunning(reason: window == nil ? "detached" : "attached")
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        let scale = min(window?.screen.scale ?? 2, 2)
        metalLayer.contentsScale = scale
        metalLayer.drawableSize = CGSize(width: bounds.width * scale, height: bounds.height * scale)
        scene?.resize(bounds.size)
        requestFrames()
    }

    @objc private func appBackground() { appActive = false; updateRunning(reason: "background") }
    @objc private func appForeground() { appActive = true; updateRunning(reason: "foreground") }

    private var shouldRun: Bool { hostVisible && appActive && window != nil && !isHidden && bounds.width > 1 }

    private func updateRunning(reason: String) {
        if shouldRun {
            meter.resume(reason: reason)
            requestFrames()
        } else {
            meter.pause(reason: reason)
            stopLink()
            wakeTimer?.invalidate()
            wakeTimer = nil
        }
    }

    func resetSun() { lastSunMinute = -1; requestFrames() }

    /// Something changed: draw until the scene settles.
    func requestFrames() {
        needsOneFrame = true
        guard shouldRun else { return }
        wakeTimer?.invalidate()
        wakeTimer = nil
        if link == nil {
            let l = CADisplayLink(target: self, selector: #selector(tick(_:)))
            l.preferredFrameRateRange = CAFrameRateRange(minimum: 20, maximum: 30, preferred: 30)
            l.add(to: .main, forMode: .common)
            link = l
            // Keep lastTime across idle sleeps so the stroll clock advances by the time slept
            // (tick caps an idle step at 30 s, so a long pause cannot fast-forward the island).
            if lastTime == 0 { lastTime = CACurrentMediaTime() }
        }
    }

    private func stopLink() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick(_ l: CADisplayLink) {
        guard let scene, shouldRun else { stopLink(); return }
        let now = l.timestamp
        let elapsed = max(0, now - lastTime)
        lastTime = now
        let date = clockOverride ?? Date()
        let minute = Int(date.timeIntervalSince1970 / 60)
        if minute != lastSunMinute {
            lastSunMinute = minute
            scene.setTime(date, place: IslandSceneHolder.shared.location.place)
        }
        scene.step(scene.needsFrames ? min(elapsed, 1.0 / 15) : min(elapsed, 30))
        render(scene, dt: min(elapsed, 0.1))
        updateTags(scene)
        if !scene.needsFrames && !needsOneFrame {
            // Nothing moves: stop drawing until the next scheduled stroll.
            stopLink()
            let wait = max(0.25, scene.secondsUntilNextEvent)
            wakeTimer = Timer.scheduledTimer(withTimeInterval: wait, repeats: false) { [weak self] _ in
                MainActor.assumeIsolated { self?.requestFrames() }
            }
        }
        needsOneFrame = false
    }

    private func render(_ scene: IslandScene, dt: TimeInterval) {
        guard inFlight < 2, let drawable = metalLayer.nextDrawable() else { return }
        do {
            let output = try RealityRenderer.CameraOutput(.singleProjection(colorTexture: drawable.texture))
            inFlight += 1
            let box = DrawableBox(drawable)
            try scene.renderer.updateAndRender(deltaTime: dt, cameraOutput: output, onComplete: { [weak self] _ in
                box.drawable.present()
                Task { @MainActor in self?.inFlight -= 1 }
            })
            meter.frameRendered()
        } catch {
            inFlight = max(0, inFlight - 1)
        }
    }

    // MARK: tags (UIKit, cheap to move every frame; also the accessibility/XCUITest targets)

    private func updateTags(_ scene: IslandScene) {
        let anchors = scene.tagAnchors()
        let live = Set(anchors.map(\.id))
        for (id, button) in tags where !live.contains(id) { button.removeFromSuperview(); tags[id] = nil }
        // Nearest villagers (lowest on screen) keep their spot; tags behind them stack upward.
        var placed: [CGRect] = []
        for a in anchors.sorted(by: { $0.point.y > $1.point.y }) {
            let button = tags[a.id] ?? makeTag(for: a)
            if button.title(for: .normal) != a.name { button.setTitle(a.name, for: .normal); button.sizeToFit() }
            let size = button.bounds.size
            var frame = CGRect(x: a.point.x - size.width / 2, y: a.point.y - size.height - 2, width: size.width, height: size.height)
            if a.visible {
                var moved = true
                while moved {
                    moved = false
                    for other in placed where other.insetBy(dx: -2, dy: -1).intersects(frame) {
                        frame.origin.y = other.minY - size.height - 2
                        moved = true
                    }
                }
                placed.append(frame)
            }
            button.frame = frame
            button.isHidden = !a.visible
            button.accessibilityLabel = "\(a.name). Opens chat."
        }
    }

    private func makeTag(for a: IslandScene.TagAnchor) -> UIButton {
        var config = UIButton.Configuration.filled()
        config.baseBackgroundColor = UIColor(red: 1, green: 0.976, blue: 0.94, alpha: 0.95)
        config.baseForegroundColor = UIColor(red: 0.42, green: 0.29, blue: 0.18, alpha: 1)
        config.cornerStyle = .capsule
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var a = attrs
            a.font = UIFont.systemFont(ofSize: 13, weight: .bold).rounded
            return a
        }
        let button = UIButton(configuration: config)
        button.setTitle(a.name, for: .normal)
        button.sizeToFit()
        button.accessibilityIdentifier = "island.bot.\(a.agentID ?? "pip")"
        button.layer.shadowColor = UIColor.black.cgColor
        button.layer.shadowOpacity = 0.12
        button.layer.shadowRadius = 3
        button.layer.shadowOffset = CGSize(width: 0, height: 1)
        let id = a.id
        button.addAction(UIAction { [weak self] _ in self?.select(id: id, voice: false) }, for: .primaryActionTriggered)
        addSubview(button)
        tags[a.id] = button
        return button
    }

    private func select(id: String, voice: Bool) {
        guard let scene, let a = scene.tagAnchors().first(where: { $0.id == id }) else { return }
        scene.greet(id)
        requestFrames()
        let resident = IslandResident(id: a.id, agentID: a.agentID, name: a.name, look: IslandVillagerLook())
        onSelect?(resident, voice)
    }

    // MARK: gestures

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard let scene, let r = scene.residentAt(g.location(in: self)) else { return }
        select(id: r.id, voice: false)
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let scene, let r = scene.residentAt(g.location(in: self)) else { return }
        select(id: r.id, voice: true)
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let scene else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        scene.cameraYaw -= Float(t.x) * 0.006
        scene.cameraPitch = min(1.1, max(0.32, scene.cameraPitch + Float(t.y) * 0.004))
        scene.updateCamera()
        requestFrames()
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard let scene else { return }
        scene.cameraZoom = min(1.35, max(0.45, scene.cameraZoom / Float(g.scale)))
        g.scale = 1
        scene.updateCamera()
        requestFrames()
    }
}

private extension UIFont {
    var rounded: UIFont {
        guard let d = fontDescriptor.withDesign(.rounded) else { return self }
        return UIFont(descriptor: d, size: pointSize)
    }
}

/// SwiftUI bridge.
struct IslandRenderContainer: UIViewRepresentable {
    let residents: [IslandResident]
    let isVisible: Bool
    let clockOverride: Date?
    let onSelect: (IslandResident, Bool) -> Void

    func makeUIView(context: Context) -> IslandRenderUIView {
        let view = IslandRenderUIView(frame: .zero)
        view.scene = IslandSceneHolder.shared.scene(date: clockOverride ?? Date())
        return view
    }

    func updateUIView(_ view: IslandRenderUIView, context: Context) {
        view.onSelect = onSelect
        if view.clockOverride != clockOverride { view.clockOverride = clockOverride; view.resetSun() }
        if let scene = view.scene {
            let before = scene.residentIDs
            scene.setResidents(residents)
            if before != scene.residentIDs { view.requestFrames() }
        }
        if view.hostVisible != isVisible { view.hostVisible = isVisible }
    }

    static func dismantleUIView(_ view: IslandRenderUIView, coordinator: ()) {
        view.hostVisible = false
    }
}
