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
        let theme = IslandTheme(rawValue: UserDefaults.standard.string(forKey: IslandTheme.storageKey) ?? "") ?? .village
        scene = try? IslandScene(date: date, place: location.place, theme: theme)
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
final class IslandRenderUIView: UIView, UIGestureRecognizerDelegate {
    override class var layerClass: AnyClass { CAMetalLayer.self }
    private var metalLayer: CAMetalLayer { layer as! CAMetalLayer }

    var scene: IslandScene? { didSet { if oldValue !== scene { requestFrames() } } }
    var onSelect: ((IslandResident, Bool) -> Void)?
    var onOpenVenue: ((String) -> Void)?
    var onOpenPlot: (() -> Void)?
    var lastMessageID: String?
    var showsInterior = false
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
        press.delegate = self
        addGestureRecognizer(press)
        let orbit = UIPanGestureRecognizer(target: self, action: #selector(panned(_:)))
        orbit.delegate = self
        addGestureRecognizer(orbit)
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
        // Dancing alone runs at 15 fps; walking and gestures at 30.
        let rate: Float = scene.ambientOnly ? 15 : 30
        if l.preferredFrameRateRange.preferred != rate {
            l.preferredFrameRateRange = CAFrameRateRange(minimum: min(rate, 20), maximum: rate, preferred: rate)
        }
        scene.step(scene.needsFrames ? min(elapsed, 1.0 / 10) : min(elapsed, 30))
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

    /// HUD cards drawn over the island (in this view's coordinates); tags steer around them.
    var avoidRects: [CGRect] = [] { didSet { if avoidRects != oldValue, let scene { updateTags(scene) } } }

    private func updateTags(_ scene: IslandScene) {
        let anchors = scene.tagAnchors()
        let live = Set(anchors.map(\.id))
        for (id, button) in tags where !live.contains(id) { button.removeFromSuperview(); tags[id] = nil }
        // Nearest villagers (lowest on screen) keep their spot; tags behind them stack upward.
        var placed: [CGRect] = []
        let now = Date()
        toyNotices = toyNotices.filter { $0.value.until > now }
        // Signs on things that don't move (buildings, plots, toys) are placed first so their spot
        // never depends on who walks by; then villagers, nearest (lowest on screen) first.
        func rank(_ a: IslandScene.TagAnchor) -> Int { a.kind == .villager ? 1 : 0 }
        let ordered = anchors.sorted { rank($0) != rank($1) ? rank($0) < rank($1) : $0.point.y > $1.point.y }
        for var a in ordered {
            if a.kind == .toy, let notice = toyNotices[a.id] { a.detail = notice.text }
            let button = tags[a.id] ?? makeTag(for: a)
            if a.kind == .toy { updateInviteActions(button, toyID: a.id, scene: scene) }
            if button.configuration?.title != a.name || button.configuration?.subtitle != a.detail {
                button.configuration?.title = a.name
                button.configuration?.subtitle = a.detail
                button.sizeToFit()
            }
            let size = button.bounds.size
            var frame = CGRect(x: a.point.x - size.width / 2, y: a.point.y - size.height - 2, width: size.width, height: size.height)
            var shown = a.visible
            if a.visible {
                // Stay on screen.
                frame.origin.x = min(max(6, frame.origin.x), max(6, bounds.width - size.width - 6))
                let clashes = { (r: CGRect) in placed.contains { $0.insetBy(dx: -2, dy: -1).intersects(r) } }
                if a.kind == .seated, clashes(frame) {
                    // Seated guests don't move: use the nearest free spot beside a neighbour's tag.
                    let start = frame
                    let spots = placed.flatMap { [CGRect(origin: CGPoint(x: $0.minX - size.width - 3, y: start.minY), size: size),
                                                  CGRect(origin: CGPoint(x: $0.maxX + 3, y: start.minY), size: size)] }
                        .filter { $0.minX >= 4 && $0.maxX <= bounds.width - 4 && !clashes($0) }
                    if let best = spots.min(by: { abs($0.midX - start.midX) < abs($1.midX - start.midX) }) { frame = best }
                }
                // Stack above tags already placed and keep clear of the HUD cards (slide right of a
                // card, or below it), until neither overlaps; a few passes settle it.
                // Once a card has pushed a tag below it, later clashes stack downward too.
                var moved = true, passes = 0, downward = false
                while moved && passes < 12 {
                    moved = false
                    passes += 1
                    for other in placed where other.insetBy(dx: -2, dy: -1).intersects(frame) {
                        frame.origin.y = downward ? other.maxY + 2 : other.minY - size.height - 2
                        moved = true
                    }
                    for card in avoidRects where card.insetBy(dx: -4, dy: -4).intersects(frame) {
                        if card.maxX + 6 + size.width <= bounds.width { frame.origin.x = card.maxX + 6 }
                        else { frame.origin.y = card.maxY + 6; downward = true }
                        moved = true
                    }
                }
                // A building's sign that had to travel far (its building is behind a HUD card)
                // would label the wrong place: hide it until the building is in view.
                if a.kind != .villager, a.kind != .seated, abs(frame.maxY - (a.point.y - 2)) > 110 {
                    shown = false
                } else {
                    placed.append(frame)
                }
            }
            button.frame = frame
            button.isHidden = !shown
            button.accessibilityLabel = Self.label(a)
        }
    }

    private static func label(_ a: IslandScene.TagAnchor) -> String {
        switch a.kind {
        case .villager: return "\(a.name). Opens chat."
        case .venue: return "\(a.name), \(a.detail ?? ""). Opens the group chat."
        case .plot: return "Open plot. \(a.detail ?? "")"
        case .seated: return a.name
        case .toy: return "\(a.name), \(a.detail ?? ""). Drag onto a bot to invite them to play."
        }
    }

    private func makeTag(for a: IslandScene.TagAnchor) -> UIButton {
        var config = UIButton.Configuration.filled()
        let ink = UIColor(red: 0.42, green: 0.29, blue: 0.18, alpha: 1)
        switch a.kind {
        case .venue:
            config.baseBackgroundColor = UIColor(red: 0.54, green: 0.37, blue: 0.24, alpha: 0.96)
            config.baseForegroundColor = UIColor(red: 1, green: 0.96, blue: 0.9, alpha: 1)
            config.cornerStyle = .medium
            config.titleAlignment = .center
        case .plot:
            config.baseBackgroundColor = UIColor(red: 1, green: 0.976, blue: 0.94, alpha: 0.75)
            config.baseForegroundColor = ink.withAlphaComponent(0.8)
            config.cornerStyle = .medium
            config.titleAlignment = .center
        case .villager, .seated:
            config.baseBackgroundColor = UIColor(red: 1, green: 0.976, blue: 0.94, alpha: 0.95)
            config.baseForegroundColor = ink
            config.cornerStyle = .capsule
        case .toy:
            config.baseBackgroundColor = UIColor(red: 1, green: 0.95, blue: 0.84, alpha: 0.95)
            config.baseForegroundColor = ink
            config.cornerStyle = .medium
            config.titleAlignment = .center
        }
        config.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 10, bottom: 4, trailing: 10)
        config.titlePadding = 1
        let titleSize: CGFloat = a.kind == .plot ? 11 : a.kind == .toy ? 12 : 13
        config.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var out = attrs
            out.font = UIFont.systemFont(ofSize: titleSize, weight: .bold).rounded
            return out
        }
        config.subtitleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { attrs in
            var out = attrs
            out.font = UIFont.systemFont(ofSize: 10, weight: .semibold).rounded
            return out
        }
        config.title = a.name
        config.subtitle = a.detail
        let button = UIButton(configuration: config)
        button.sizeToFit()
        switch a.kind {
        case .villager: button.accessibilityIdentifier = "island.bot.\(a.agentID ?? "pip")"
        case .venue: button.accessibilityIdentifier = "island.building.\(a.id.dropFirst("venue.".count))"
        case .plot: button.accessibilityIdentifier = "island.\(a.id)"
        case .seated:
            button.accessibilityIdentifier = "island.room.member.\(a.agentID ?? "pip")"
            button.isUserInteractionEnabled = false
        case .toy:
            button.accessibilityIdentifier = "island.\(a.id)"
            let drag = UIPanGestureRecognizer(target: self, action: #selector(toyDragged(_:)))
            button.addGestureRecognizer(drag)
        }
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
        switch a.kind {
        case .venue:
            let venueID = String(id.dropFirst("venue.".count))
            scene.enterVenue(venueID) { [weak self] in self?.onOpenVenue?(venueID) }
            requestFrames()
            return
        case .plot:
            onOpenPlot?()
            return
        case .seated:
            return
        case .toy:
            showToyNotice(id, "Drag onto a bot to invite them to play")
            return
        case .villager:
            break
        }
        scene.greet(id)
        requestFrames()
        let resident = IslandResident(id: a.id, agentID: a.agentID, name: a.name, look: IslandVillagerLook())
        onSelect?(resident, voice)
    }

    // MARK: gestures

    @objc private func tapped(_ g: UITapGestureRecognizer) {
        guard let scene else { return }
        if let r = scene.residentAt(g.location(in: self)) {
            select(id: r.id, voice: false)
        } else if let venueID = scene.venueAt(g.location(in: self)) {
            select(id: "venue.\(venueID)", voice: false)
        }
    }

    @objc private func pressed(_ g: UILongPressGestureRecognizer) {
        guard g.state == .began, let scene, let r = scene.residentAt(g.location(in: self)) else { return }
        select(id: r.id, voice: true)
    }

    @objc private func panned(_ g: UIPanGestureRecognizer) {
        guard let scene, scene.interior == nil else { return }
        let t = g.translation(in: self)
        g.setTranslation(.zero, in: self)
        scene.cameraYaw -= Float(t.x) * 0.006
        scene.cameraPitch = min(1.1, max(0.32, scene.cameraPitch + Float(t.y) * 0.004))
        scene.updateCamera()
        requestFrames()
    }

    // MARK: beach toys (drag a toy's tag onto a bot)

    private var toyNotices: [String: (text: String, until: Date)] = [:]
    private var noticeTimer: Timer?
    private var dragGhost: UILabel?
    private var inviteActionKeys: [String: String] = [:]

    /// Island orbit and long-press stay out of the way while a toy tag is dragged.
    func gestureRecognizer(_ g: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        !(touch.view.map { v in tags.contains { $0.key.hasPrefix("toy.") && $0.value === v } } ?? false)
    }

    private func toyID(for view: UIView?) -> String? {
        tags.first { $0.key.hasPrefix("toy.") && $0.value === view }?.key
    }

    @objc private func toyDragged(_ g: UIPanGestureRecognizer) {
        guard let id = toyID(for: g.view), let toy = IslandToy(rawValue: String(id.dropFirst("toy.".count))) else { return }
        let p = g.location(in: self)
        switch g.state {
        case .began:
            let ghost = UILabel()
            ghost.text = toy.emoji
            ghost.font = .systemFont(ofSize: 34)
            ghost.sizeToFit()
            ghost.center = p
            ghost.isUserInteractionEnabled = false
            addSubview(ghost)
            dragGhost = ghost
            g.view?.alpha = 0.55
        case .changed:
            dragGhost?.center = p
        case .ended:
            finishDrag(g)
            drop(toy, toyID: id, at: p)
        default:
            finishDrag(g)
        }
    }

    private func finishDrag(_ g: UIGestureRecognizer) {
        dragGhost?.removeFromSuperview()
        dragGhost = nil
        g.view?.alpha = 1
    }

    /// The bot under a drop point: its name tag first (that's what people aim at), then its body.
    private func resident(at p: CGPoint) -> String? {
        if let hit = tags.first(where: { $0.value.accessibilityIdentifier?.hasPrefix("island.bot.") == true && !$0.value.isHidden
            && $0.value.frame.insetBy(dx: -10, dy: -10).contains(p) }) { return hit.key }
        return scene?.residentAt(p, radius: 56)?.id
    }

    private func drop(_ toy: IslandToy, toyID: String, at p: CGPoint) {
        guard let residentID = resident(at: p) else {
            showToyNotice(toyID, "Drop it on a bot to invite them")
            return
        }
        invite(residentID, to: toy, toyID: toyID)
    }

    private func invite(_ residentID: String, to toy: IslandToy, toyID: String) {
        guard let scene else { return }
        switch scene.invite(residentID, to: toy) {
        case .onTheWay:
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            toyNotices[toyID] = nil
        case .dark: showToyNotice(toyID, "It's dark · the toys rest till morning")
        case .unavailable(let name): showToyNotice(toyID, "\(name) is inside right now")
        case .unknown: showToyNotice(toyID, "Drop it on a bot to invite them")
        }
        requestFrames()
        updateTags(scene)
    }

    private func showToyNotice(_ toyID: String, _ text: String) {
        toyNotices[toyID] = (text, Date().addingTimeInterval(3))
        if let scene { updateTags(scene) }
        noticeTimer?.invalidate()
        noticeTimer = Timer.scheduledTimer(withTimeInterval: 3.1, repeats: false) { [weak self] _ in
            MainActor.assumeIsolated { if let self, let scene = self.scene { self.updateTags(scene) } }
        }
    }

    /// VoiceOver can't drag: each toy offers "Invite <bot> to play" for the bots on screen.
    private func updateInviteActions(_ button: UIButton, toyID: String, scene: IslandScene) {
        let residents = scene.invitableResidents
        let key = residents.map(\.id).joined(separator: ",")
        guard inviteActionKeys[toyID] != key, let toy = IslandToy(rawValue: String(toyID.dropFirst("toy.".count))) else { return }
        inviteActionKeys[toyID] = key
        button.accessibilityCustomActions = residents.map { r in
            UIAccessibilityCustomAction(name: "Invite \(r.name) to play") { [weak self] _ in
                self?.invite(r.id, to: toy, toyID: toyID)
                return true
            }
        }
    }

    @objc private func pinched(_ g: UIPinchGestureRecognizer) {
        guard let scene, scene.interior == nil else { return }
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
    var venues: [IslandVenue] = []
    var level = 1
    /// Set when this view shows the inside of a building instead of the island.
    var interior: (venue: IslandVenue, members: [IslandResident])? = nil
    /// Newest message in the open room: its sender gestures.
    var lastMessage: (id: String, speakerID: String?)? = nil
    var onOpenVenue: (String) -> Void = { _ in }
    var onOpenPlot: () -> Void = {}
    var avoidRects: [CGRect] = []
    var theme: IslandTheme = .village
    let onSelect: (IslandResident, Bool) -> Void

    func makeUIView(context: Context) -> IslandRenderUIView {
        let view = IslandRenderUIView(frame: .zero)
        view.scene = IslandSceneHolder.shared.scene(date: clockOverride ?? Date())
        return view
    }

    func updateUIView(_ view: IslandRenderUIView, context: Context) {
        view.onSelect = onSelect
        view.onOpenVenue = onOpenVenue
        view.onOpenPlot = onOpenPlot
        view.avoidRects = avoidRects
        if view.clockOverride != clockOverride { view.clockOverride = clockOverride; view.resetSun() }
        if let scene = view.scene, isVisible {
            if scene.theme != theme { scene.setTheme(theme); view.requestFrames() }
            if let pip = residents.first(where: \.isPip) { scene.setPipName(pip.name) }
            let before = scene.residentIDs
            scene.setResidents(residents)
            let venuesBefore = scene.venues
            scene.setVenues(venues, level: level)
            view.showsInterior = interior != nil
            if let interior {
                if scene.interiorVenueID != interior.venue.id { view.requestFrames() }
                scene.showInterior(of: interior.venue, members: interior.members)
                if let last = lastMessage, last.id != view.lastMessageID {
                    if view.lastMessageID != nil, let speaker = last.speakerID { scene.memberSpoke(speaker); view.requestFrames() }
                    view.lastMessageID = last.id
                }
            } else if scene.interior != nil {
                scene.leaveInterior()
                view.requestFrames()
            }
            if before != scene.residentIDs || venuesBefore != scene.venues { view.requestFrames() }
        }
        if view.hostVisible != isVisible { view.hostVisible = isVisible }
    }

    static func dismantleUIView(_ view: IslandRenderUIView, coordinator: ()) {
        view.hostVisible = false
        if view.showsInterior { view.scene?.leaveInterior() }
    }
}
