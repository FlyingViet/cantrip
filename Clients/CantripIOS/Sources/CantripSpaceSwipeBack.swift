import SwiftUI
#if os(iOS)
import UIKit
import UIKit.UIGestureRecognizerSubclass
#endif

/// Pure geometry and completion thresholds for leading-edge interactive swipe-back from an open Space.
/// Shared across Cantrip Agent (iPhone, iPhone Duo folded/unfolded, iPad) and Familiar.
enum CantripSpaceSwipeLogic {
    /// Leading-edge capture band (pt) from the Space container's left edge.
    /// Wide enough for reliable one-handed edge swipes near curved Duo corners while leaving
    /// horizontal tables, sliders, carousels, and maps inside Space WebViews untouched.
    static let edgeWidth: CGFloat = 36
    /// Minimum horizontal-to-vertical dominance ratio so vertical scrolling near the edge wins.
    static let horizontalSlopeRatio: CGFloat = 1.25
    static let maxFinishDuration: TimeInterval = 0.26
    static let minFinishDuration: TimeInterval = 0.12

    /// Returns true only when `point` falls inside the container's leading-edge capture band.
    static func isInLeadingEdge(_ point: CGPoint, in bounds: CGRect, edgeWidth: CGFloat = edgeWidth) -> Bool {
        guard bounds.width > 0, bounds.height > 0, bounds.contains(point) else { return false }
        return (point.x - bounds.minX) <= edgeWidth
    }

    /// Requires a predominantly rightward gesture so vertical scrolling near the leading edge proceeds naturally.
    static func shouldBegin(translation: CGSize, velocity: CGPoint) -> Bool {
        if abs(velocity.x) > 1 || abs(velocity.y) > 1 {
            return velocity.x > 0 && abs(velocity.x) > abs(velocity.y) * horizontalSlopeRatio
        }
        return translation.width > 0 && abs(translation.width) > abs(translation.height) * horizontalSlopeRatio
    }

    /// Completes dismissal when dragged past 30% of width (capped at 180pt so wide unfolded Duo/iPad
    /// screens stay effortless one-handed), flicked past predicted threshold, or briskly flicked.
    static func shouldComplete(offset: CGFloat, velocityX: CGFloat, width: CGFloat) -> Bool {
        guard width > 0 else { return false }
        let clampedOffset = max(0, offset)
        let predicted = clampedOffset + max(0, velocityX) * 0.18
        let distanceThreshold = min(width * 0.30, 180)
        let predictedThreshold = min(width * 0.45, 240)
        return clampedOffset >= distanceThreshold
            || (clampedOffset >= 24 && predicted >= predictedThreshold)
            || (clampedOffset >= 20 && velocityX >= 520)
    }

    static func progress(offset: CGFloat, width: CGFloat) -> CGFloat {
        width > 0 ? min(max(offset / width, 0), 1) : 0
    }

    static func finishDuration(offset: CGFloat, width: CGFloat, velocityX: CGFloat) -> TimeInterval {
        let remaining = max(width - max(0, offset), 0)
        guard width > 0, remaining > 0 else { return minFinishDuration }
        let byDistance = maxFinishDuration * Double(remaining / width)
        let byVelocity = velocityX > 80 ? Double(remaining / velocityX) : .infinity
        return min(max(min(byDistance, byVelocity), minFinishDuration), maxFinishDuration)
    }
}

extension View {
    /// Adds a leading-edge interactive swipe-back gesture over an open Space (including its WKWebView)
    /// that cancels underlying WebView/SwiftUI taps, leaves interior horizontal scrolling untouched,
    /// and glides smoothly back to the previous screen. A page that isn't removed when dismissed must
    /// turn `isEnabled` off while closed, which also puts it back in place for the next time.
    func cantripSpaceSwipeBack(
        isEnabled: Bool = true,
        onDismissBySwipe: @escaping () -> Void
    ) -> some View {
        #if os(iOS)
        modifier(CantripSpaceSwipeBackModifier(isEnabled: isEnabled, onDismissBySwipe: onDismissBySwipe))
        #else
        self
        #endif
    }
}

#if os(iOS)
private struct CantripSpaceSwipeBackModifier: ViewModifier {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    let isEnabled: Bool
    let onDismissBySwipe: () -> Void

    @State private var dragOffset: CGFloat = 0
    @State private var containerWidth: CGFloat = 0
    @State private var isFinishing = false

    func body(content: Content) -> some View {
        let progress = CantripSpaceSwipeLogic.progress(offset: dragOffset, width: containerWidth)
        ZStack(alignment: .leading) {
            if dragOffset > 0 {
                Color.black
                    .opacity(0.28 * (1 - progress))
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
            }

            content
                .shadow(color: dragOffset > 0 ? Color.black.opacity(0.45) : .clear, radius: 14, x: -4, y: 0)
                .offset(x: dragOffset)
                .allowsHitTesting(dragOffset == 0 && !isFinishing)
        }
        // Keep the anchor stationary outside `.offset(x: dragOffset)` so `translation(in: anchor)`
        // tracks the finger 1:1 without coordinate feedback jitter.
        .background {
            CantripSpaceEdgeSwipeInstaller(
                isEnabled: isEnabled && !isFinishing,
                onChanged: { offset in
                    guard !isFinishing else { return }
                    dragOffset = max(0, offset)
                },
                onEnded: { offset, velocityX in
                    handleRelease(offset: offset, velocityX: velocityX)
                },
                onCancelled: {
                    guard !isFinishing else { return }
                    withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
                        dragOffset = 0
                    }
                }
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { width in
            if width > 0 { containerWidth = width }
        }
        .onChange(of: isEnabled) { _, enabled in
            // A page that stays mounted while closed (Familiar's chat) must come back on screen: a
            // finished swipe left it past the trailing edge with its drag still marked as finishing.
            guard !enabled else { return }
            isFinishing = false
            dragOffset = 0
        }
    }

    private func handleRelease(offset: CGFloat, velocityX: CGFloat) {
        guard !isFinishing else { return }
        let width = max(containerWidth, 320)
        if CantripSpaceSwipeLogic.shouldComplete(offset: offset, velocityX: velocityX, width: width) {
            isFinishing = true
            if reduceMotion {
                onDismissBySwipe()
            } else {
                let duration = CantripSpaceSwipeLogic.finishDuration(
                    offset: offset,
                    width: width,
                    velocityX: velocityX
                )
                withAnimation(.easeOut(duration: duration), completionCriteria: .removed) {
                    dragOffset = width + 24
                } completion: {
                    // Closed another way (Back) while it slid out: nothing left to dismiss.
                    guard isFinishing else { return }
                    onDismissBySwipe()
                }
            }
        } else {
            withAnimation(reduceMotion ? nil : .interactiveSpring(response: 0.28, dampingFraction: 0.88)) {
                dragOffset = 0
            }
        }
    }
}

/// UIKit pan recognizer constrained to the Space container's leading-edge band.
/// Immediately fails in `touchesBegan` for touches outside `edgeWidth` so interior horizontal
/// scrolls, sliders, maps, and taps inside WKWebView experience zero delay.
/// Not final: tests subclass it to report a scripted finger.
class CantripSpaceEdgePanRecognizer: UIPanGestureRecognizer {
    weak var anchorView: UIView?
    var edgeWidth: CGFloat = CantripSpaceSwipeLogic.edgeWidth
    var canStart: () -> Bool = { true }

    override init(target: Any?, action: Selector?) {
        super.init(target: target, action: action)
        maximumNumberOfTouches = 1
        cancelsTouchesInView = true
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        guard canStart(),
              let anchor = anchorView,
              !anchor.isHidden,
              anchor.alpha > 0.01,
              let window = anchor.window,
              !Self.hasModalAbove(anchor, in: window),
              let touch = touches.first else {
            state = .failed
            return
        }
        let point = touch.location(in: anchor)
        if !CantripSpaceSwipeLogic.isInLeadingEdge(point, in: anchor.bounds, edgeWidth: edgeWidth) {
            state = .failed
        }
    }

    /// Returns true only when another modal (sheet/alert/dialog) is presented *above* the view
    /// controller hosting `anchor`. A Space hosted inside the topmost sheet (e.g. compact iPhone
    /// Inspector sheet) remains swipeable while any modal presented on top of it blocks swipe-back.
    static func hasModalAbove(_ anchor: UIView, in window: UIWindow) -> Bool {
        guard let root = window.rootViewController else { return false }
        var topmost = root
        while let presented = topmost.presentedViewController, !presented.isBeingDismissed {
            topmost = presented
        }
        if topmost === root { return false }
        return !anchor.isDescendant(of: topmost.view)
    }
}

private struct CantripSpaceEdgeSwipeInstaller: UIViewRepresentable {
    let isEnabled: Bool
    let onChanged: (CGFloat) -> Void
    let onEnded: (CGFloat, CGFloat) -> Void
    let onCancelled: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(isEnabled: isEnabled, onChanged: onChanged, onEnded: onEnded, onCancelled: onCancelled)
    }

    func makeUIView(context: Context) -> AnchorView {
        let view = AnchorView()
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        view.onWindowChange = { [weak coordinator = context.coordinator, weak view] window in
            coordinator?.attach(anchor: view, to: window)
        }
        return view
    }

    func updateUIView(_ uiView: AnchorView, context: Context) {
        let coordinator = context.coordinator
        coordinator.isEnabled = isEnabled
        coordinator.onChanged = onChanged
        coordinator.onEnded = onEnded
        coordinator.onCancelled = onCancelled
        coordinator.attach(anchor: uiView, to: uiView.window)
    }

    static func dismantleUIView(_ uiView: AnchorView, coordinator: Coordinator) {
        uiView.onWindowChange = nil
        coordinator.detach()
    }

    final class AnchorView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?

        override func willMove(toWindow newWindow: UIWindow?) {
            super.willMove(toWindow: newWindow)
            if newWindow == nil {
                onWindowChange?(nil)
            }
        }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    @MainActor
    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        var isEnabled: Bool
        var onChanged: (CGFloat) -> Void
        var onEnded: (CGFloat, CGFloat) -> Void
        var onCancelled: () -> Void

        private weak var attachedWindow: UIWindow?
        private var recognizer: CantripSpaceEdgePanRecognizer?

        init(
            isEnabled: Bool,
            onChanged: @escaping (CGFloat) -> Void,
            onEnded: @escaping (CGFloat, CGFloat) -> Void,
            onCancelled: @escaping () -> Void
        ) {
            self.isEnabled = isEnabled
            self.onChanged = onChanged
            self.onEnded = onEnded
            self.onCancelled = onCancelled
        }

        func attach(anchor: UIView?, to window: UIWindow?) {
            guard isEnabled, let anchor, let window else {
                detach()
                return
            }
            if attachedWindow === window, let recognizer {
                recognizer.anchorView = anchor
                recognizer.isEnabled = true
                return
            }
            detach()
            let gr = CantripSpaceEdgePanRecognizer(target: self, action: #selector(handlePan(_:)))
            gr.anchorView = anchor
            gr.delegate = self
            gr.canStart = { [weak self] in self?.isEnabled == true }
            window.addGestureRecognizer(gr)
            attachedWindow = window
            recognizer = gr
        }

        func detach() {
            if let recognizer {
                recognizer.view?.removeGestureRecognizer(recognizer)
                recognizer.anchorView = nil
            }
            recognizer = nil
            attachedWindow = nil
        }

        @objc private func handlePan(_ gr: CantripSpaceEdgePanRecognizer) {
            guard let anchor = gr.anchorView else { return }
            let tx = max(0, gr.translation(in: anchor).x)
            let vx = gr.velocity(in: anchor).x
            switch gr.state {
            case .began:
                CantripSwipeTaps.moved(CGSize(width: max(CantripSwipeTaps.slop, tx), height: 0))
                UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
                onChanged(tx)
            case .changed:
                CantripSwipeTaps.moved(CGSize(width: max(CantripSwipeTaps.slop, tx), height: 0))
                onChanged(tx)
            case .ended:
                CantripSwipeTaps.ended()
                onEnded(tx, vx)
            case .cancelled, .failed:
                CantripSwipeTaps.ended()
                onCancelled()
            default:
                break
            }
        }

        func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
            guard isEnabled,
                  let pan = gestureRecognizer as? CantripSpaceEdgePanRecognizer,
                  let anchor = pan.anchorView,
                  let window = anchor.window,
                  !CantripSpaceEdgePanRecognizer.hasModalAbove(anchor, in: window) else {
                return false
            }
            let translation = pan.translation(in: anchor)
            let velocity = pan.velocity(in: anchor)
            return CantripSpaceSwipeLogic.shouldBegin(
                translation: CGSize(width: translation.x, height: translation.y),
                velocity: velocity
            )
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldBeRequiredToFailBy otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            guard gestureRecognizer === recognizer,
                  otherGestureRecognizer !== gestureRecognizer,
                  otherGestureRecognizer.view != nil else {
                return false
            }
            let typeName = String(describing: type(of: otherGestureRecognizer))
            if typeName.hasPrefix("_UISystem") || typeName.contains("SystemGesture") {
                return false
            }
            // Touches outside the 36pt leading edge fail immediately in `touchesBegan`, so requiring
            // WKWebView (UIWebTouchEventsGestureRecognizer, UIScrollViewPanGestureRecognizer) and
            // SwiftUI hosting gestures to wait here ONLY affects leading-edge touches and ensures
            // WKWebView never steals the edge swipe or fires DOM clicks.
            return true
        }

        func gestureRecognizer(
            _ gestureRecognizer: UIGestureRecognizer,
            shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
        ) -> Bool {
            let typeName = String(describing: type(of: otherGestureRecognizer))
            return typeName.hasPrefix("_UISystem") || typeName.contains("SystemGesture")
        }
    }
}
#endif
