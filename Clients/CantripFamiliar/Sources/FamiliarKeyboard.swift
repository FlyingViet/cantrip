import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

// MARK: - Keyboard Dismissal on Tap

@MainActor
enum FamiliarKeyboard {
    /// Resigns whichever responder currently holds keyboard focus.
    static func dismiss(in window: UIWindow? = nil) {
        #if canImport(UIKit)
        window?.endEditing(true)
        for scene in UIApplication.shared.connectedScenes {
            guard let windowScene = scene as? UIWindowScene else { continue }
            for sceneWindow in windowScene.windows {
                sceneWindow.endEditing(true)
            }
        }
        UIApplication.shared.sendAction(#selector(UIResponder.resignFirstResponder), to: nil, from: nil, for: nil)
        #endif
    }

    #if canImport(UIKit)
    static func hasActiveTextInput(in window: UIWindow? = nil) -> Bool {
        if let responder = window?.familiarFirstResponder(), isTextInputResponder(responder) {
            return true
        }
        if let responder = UIResponder.familiarCurrentFirstResponder, isTextInputResponder(responder) {
            return true
        }
        return false
    }

    private static func isTextInputResponder(_ responder: UIResponder) -> Bool {
        responder is UITextInput || responder is UIKeyInput || responder is UITextField || responder is UITextView
    }
    #endif
}

#if canImport(UIKit)
private extension UIView {
    func familiarFirstResponder() -> UIView? {
        if isFirstResponder { return self }
        for subview in subviews {
            if let found = subview.familiarFirstResponder() {
                return found
            }
        }
        return nil
    }
}

private extension UIResponder {
    @MainActor private static weak var _familiarCurrentFirstResponder: UIResponder?

    @MainActor
    static var familiarCurrentFirstResponder: UIResponder? {
        _familiarCurrentFirstResponder = nil
        UIApplication.shared.sendAction(#selector(familiarTrapFirstResponder), to: nil, from: nil, for: nil)
        return _familiarCurrentFirstResponder
    }

    @objc private func familiarTrapFirstResponder() {
        UIResponder._familiarCurrentFirstResponder = self
    }
}

@MainActor
enum FamiliarKeyboardKeepZones {
    private final class Box {
        weak var view: UIView?
        init(_ view: UIView) { self.view = view }
    }

    private static var boxes: [Box] = []

    static func register(_ view: UIView) {
        boxes.removeAll { $0.view == nil || $0.view === view }
        boxes.append(Box(view))
    }

    static func unregister(_ view: UIView) {
        boxes.removeAll { $0.view == nil || $0.view === view }
    }

    static func contains(pointInWindow point: CGPoint, window: UIWindow, touchView: UIView) -> Bool {
        boxes.removeAll { $0.view == nil }
        for box in boxes {
            guard let zone = box.view, zone.window === window, isVisible(zone) else { continue }
            if isCoveredByModal(zone, touchView: touchView) { continue }
            let local = zone.convert(point, from: window)
            if zone.bounds.contains(local) {
                return true
            }
        }
        return false
    }

    private static func isVisible(_ view: UIView) -> Bool {
        var current: UIView? = view
        while let node = current {
            if node.isHidden || node.alpha < 0.01 { return false }
            current = node.superview
        }
        return true
    }

    private static func isCoveredByModal(_ zone: UIView, touchView: UIView) -> Bool {
        var responder: UIResponder? = zone.next
        while let current = responder {
            if let vc = current as? UIViewController, let presented = vc.presentedViewController {
                if touchView.isDescendant(of: presented.view) {
                    return true
                }
            }
            responder = current.next
        }
        return false
    }
}

@MainActor
enum FamiliarKeyboardTapFilter {
    /// Returns true when tapping `touchView` at `pointInWindow` should dismiss an active text keyboard.
    static func shouldDismiss(touchView: UIView?, pointInWindow: CGPoint, window: UIWindow?) -> Bool {
        guard let touchView else { return false }
        var current: UIView? = touchView
        while let node = current {
            if node is UITextField || node is UITextView || node is UISearchBar || node is UITextInput {
                return false
            }
            if node is UIControl {
                return false
            }
            let className = NSStringFromClass(type(of: node))
            if className.hasPrefix("WK")
                || className.contains("TextSelection")
                || className.contains("EditMenu")
                || className.contains("Callout") {
                return false
            }
            current = node.superview
        }
        if let window, FamiliarKeyboardKeepZones.contains(pointInWindow: pointInWindow, window: window, touchView: touchView) {
            return false
        }
        return true
    }
}

private final class FamiliarKeyboardTapRecognizer: UITapGestureRecognizer {}

private final class FamiliarKeyboardTapDelegate: NSObject, UIGestureRecognizerDelegate {
    @MainActor
    func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldReceive touch: UITouch) -> Bool {
        let window = touch.window ?? gestureRecognizer.view?.window ?? (gestureRecognizer.view as? UIWindow)
        guard FamiliarKeyboard.hasActiveTextInput(in: window) else { return false }
        let point = touch.location(in: window)
        return FamiliarKeyboardTapFilter.shouldDismiss(touchView: touch.view, pointInWindow: point, window: window)
    }

    func gestureRecognizer(
        _ gestureRecognizer: UIGestureRecognizer,
        shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer
    ) -> Bool {
        true
    }
}

private struct FamiliarKeyboardDismissInstaller: UIViewRepresentable {
    final class Coordinator {
        let delegate = FamiliarKeyboardTapDelegate()
        weak var installedWindow: UIWindow?
        weak var recognizer: FamiliarKeyboardTapRecognizer?

        @MainActor
        @objc func handleTap(_ gesture: UITapGestureRecognizer) {
            guard gesture.state == .ended else { return }
            let window = gesture.view as? UIWindow ?? gesture.view?.window
            FamiliarKeyboard.dismiss(in: window)
        }

        @MainActor
        func attachIfNeeded(to window: UIWindow?) {
            guard let window else { return }
            if installedWindow === window, recognizer != nil { return }
            detach()
            if window.gestureRecognizers?.contains(where: { $0 is FamiliarKeyboardTapRecognizer }) == true {
                return
            }
            let tap = FamiliarKeyboardTapRecognizer(target: self, action: #selector(handleTap(_:)))
            tap.cancelsTouchesInView = false
            tap.delaysTouchesBegan = false
            tap.delaysTouchesEnded = false
            tap.delegate = delegate
            window.addGestureRecognizer(tap)
            installedWindow = window
            recognizer = tap
        }

        @MainActor
        func detach() {
            if let window = installedWindow, let recognizer {
                window.removeGestureRecognizer(recognizer)
            }
            installedWindow = nil
            recognizer = nil
        }
    }

    final class ObserverView: UIView {
        var onWindowChange: ((UIWindow?) -> Void)?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            onWindowChange?(window)
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> ObserverView {
        let view = ObserverView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        let coordinator = context.coordinator
        view.onWindowChange = { window in
            Task { @MainActor in
                coordinator.attachIfNeeded(to: window)
            }
        }
        return view
    }

    func updateUIView(_ uiView: ObserverView, context: Context) {
        context.coordinator.attachIfNeeded(to: uiView.window)
    }

    static func dismantleUIView(_ uiView: ObserverView, coordinator: Coordinator) {
        coordinator.detach()
    }
}

private struct FamiliarKeepKeyboardZone: UIViewRepresentable {
    final class MarkerView: UIView {
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil {
                FamiliarKeyboardKeepZones.register(self)
            } else {
                FamiliarKeyboardKeepZones.unregister(self)
            }
        }
    }

    func makeUIView(context: Context) -> MarkerView {
        let view = MarkerView(frame: .zero)
        view.backgroundColor = .clear
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: MarkerView, context: Context) {
        if uiView.window != nil {
            FamiliarKeyboardKeepZones.register(uiView)
        }
    }

    static func dismantleUIView(_ uiView: MarkerView, coordinator: ()) {
        FamiliarKeyboardKeepZones.unregister(uiView)
    }
}
#endif

extension View {
    /// Installs a window-level tap recognizer that dismisses the keyboard when tapping outside
    /// active text inputs and keep-keyboard zones, without interfering with buttons or swipes.
    func familiarDismissKeyboardOnTap() -> some View {
        #if canImport(UIKit)
        background {
            FamiliarKeyboardDismissInstaller()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #else
        self
        #endif
    }

    /// Marks an input bar (such as a chat composer or search bar) so tapping its inline controls
    /// (Send, Clear, Add) doesn't race with tap-to-dismiss.
    func familiarKeepKeyboardOnTap() -> some View {
        #if canImport(UIKit)
        background {
            FamiliarKeepKeyboardZone()
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        #else
        self
        #endif
    }
}

