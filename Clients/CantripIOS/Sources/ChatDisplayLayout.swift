import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

struct ChatDisplayTraits: Equatable {
    var hasVerticalBar = false
    /// The window (not the keyboard-shortened content) is wider than tall.
    var isLandscape = false
    /// iPhone Duo folded shut, on its outer display: the iPhone layout in either orientation.
    var isFolded = false
    /// False on iPad, which keeps its own split navigation.
    var allowsSidebarLayout = true

    /// The hinge reported open (an iPhone Duo unfolded); false until it reports and on other devices.
    var isHingeOpen = false

    /// iPhone Duo unfolded, upright or on its side: a navigation rail on the right (sidebar toggle,
    /// model and app settings, the chat's actions), and a Gateway Mac-style sidebar can show beside
    /// the chat. Folded windows and other iPhones keep the iPhone layout.
    var isUnfoldedDuo: Bool { allowsSidebarLayout && !isFolded && (hasVerticalBar || isHingeOpen) }

    /// Header actions go to the system's vertical bar wherever there is one.
    var placesActionsInVerticalBar: Bool { hasVerticalBar }

    /// Unfolded upright, the system's bar runs along the top, so the app draws the rail itself.
    var usesAppRail: Bool { isUnfoldedDuo && !hasVerticalBar }

    /// An iPhone Duo in any pose: its navigation bar holds the actions (Settings included) and Home's
    /// sections live in the left menu, not a bottom bar — even when the system vertical bar is disabled.
    var hasDuoBar: Bool { hasVerticalBar || usesAppRail || (allowsSidebarLayout && isFolded) }
}

private struct ChatDisplayTraitsKey: EnvironmentKey {
    static let defaultValue = ChatDisplayTraits()
}

extension EnvironmentValues {
    var chatDisplayTraits: ChatDisplayTraits {
        get { self[ChatDisplayTraitsKey.self] }
        set { self[ChatDisplayTraitsKey.self] = newValue }
    }
}

struct ChatDisplayObserver: ViewModifier {
    @State private var traits = ChatDisplayTraits()
    /// Reports the traits to the view applying the observer, which can't read this environment.
    var onChange: (ChatDisplayTraits) -> Void = { _ in }

    func body(content: Content) -> some View {
        content
            .environment(\.chatDisplayTraits, traits)
            .onChange(of: traits, initial: true) { _, value in onChange(value) }
            .onAppear {
                #if os(iOS)
                traits.allowsSidebarLayout = UIDevice.current.userInterfaceIdiom == .phone
                #endif
            }
            .background {
                #if os(iOS)
                // The window's own shape: the keyboard never turns a portrait window landscape.
                ChatWindowShapeObserver { traits.isLandscape = $0 }
                    .ignoresSafeArea()
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                #else
                Color.clear
                    .ignoresSafeArea()
                    .onGeometryChange(for: Bool.self) { $0.size.width > $0.size.height } action: {
                        traits.isLandscape = $0
                    }
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                #endif
            }
            .background {
                #if AGENTGATEWAY_DUO_SDK
                if #available(iOS 27.1, *) {
                    ChatVerticalBarObserver { traits.hasVerticalBar = $0 }
                        .frame(width: 0, height: 0)
                        .allowsHitTesting(false)
                        .accessibilityHidden(true)
                }
                #endif
            }
            .modifier(ChatHingeObserver { closed, open in
                traits.isFolded = closed
                traits.isHingeOpen = open
            })
    }
}

/// Reports whether an iPhone Duo is folded shut, and whether it is open; never on other devices.
private struct ChatHingeObserver: ViewModifier {
    let onChange: (_ closed: Bool, _ open: Bool) -> Void

    @ViewBuilder func body(content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            content.onHingeChange { _, context in
                let status = context.hinge?.status
                onChange(status == .closed, status != nil && status != .closed)
            }
        } else {
            content
        }
        #else
        content
        #endif
    }
}

#if os(iOS)
/// The hosting window's bounds, which (unlike the safe area) don't shrink for the keyboard.
private struct ChatWindowShapeObserver: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> Probe { Probe() }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class Probe: UIView {
        var onChange: ((Bool) -> Void)?
        private var reportedValue: Bool?

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        override func layoutSubviews() {
            super.layoutSubviews()
            report()
        }

        func report() {
            // Deliver after SwiftUI's update; rotating or unfolding resizes this view and lays it out.
            DispatchQueue.main.async { [weak self] in
                guard let self, let window = self.window else { return }
                let value = window.bounds.width > window.bounds.height
                guard value != self.reportedValue else { return }
                self.reportedValue = value
                self.onChange?(value)
            }
        }
    }
}
#endif

struct ChatAdaptiveToolbar: ViewModifier {
    @ViewBuilder func body(content: Content) -> some View {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *) {
            content.toolbarVerticalBehavior(.automatic)
        } else {
            content
        }
        #else
        content
        #endif
    }
}

/// Which set of bar items the chat header shows; the header's toolbar is rebuilt when it changes.
struct ChatToolbarLayout: Hashable {
    let verticalBar: Bool
    let unfoldedDuo: Bool

    init(traits: ChatDisplayTraits) {
        verticalBar = traits.placesActionsInVerticalBar
        unfoldedDuo = traits.isUnfoldedDuo
    }
}

struct ChatNavigationActions<Leading: View, Settings: View, Trailing: View>: ViewModifier {
    @Environment(\.chatDisplayTraits) private var displayTraits
    var showsHorizontalBar = false
    /// Cantrip Home, whose tab bar takes the bottom of the vertical bar: its leading action, settings
    /// and its trailing action, all at the top.
    var sharesVerticalBarWithTabBar = false
    /// The iPhone Duo's one navigation bar (`CantripDuoVerticalBar`, attached by ChatView) holds
    /// the actions, so none go to the vertical bar from here.
    var usesDuoBar = false
    /// The unfolded iPhone Duo's rail: a sidebar toggle at the top (the tab's Model Settings is
    /// the first item in its menu).
    var sidebarToggle: AnyView? = nil
    /// Leaves the leading action out of the rail (the sidebar it would open is showing).
    var hidesLeadingInRail = false
    /// View Mac, just above the menu.
    var mac: AnyView? = nil
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var settings: () -> Settings
    @ViewBuilder var trailing: () -> Trailing

    private var usesVerticalBar: Bool { displayTraits.placesActionsInVerticalBar }

    func body(content: Content) -> some View {
        content
            .toolbar(usesVerticalBar || showsHorizontalBar ? .visible : .hidden, for: .navigationBar)
            .toolbar(usesVerticalBar && usesDuoBar ? .automatic
                        : usesVerticalBar && !sharesVerticalBarWithTabBar && !hidesLeadingInRail ? .visible : .hidden,
                     for: .bottomBar)
            .toolbar { actions }
            .modifier(ChatAdaptiveToolbar())
    }

    @ToolbarContentBuilder private var actions: some ToolbarContent {
        #if AGENTGATEWAY_DUO_SDK
        if #available(iOS 27.1, *), usesVerticalBar {
            // On the Duo its one navigation bar holds them.
            if !usesDuoBar {
                if let sidebarToggle, displayTraits.isUnfoldedDuo {
                    ToolbarItem(placement: .topBarTrailing) { sidebarToggle }
                        .axisBehavior(.verticalPreferred)
                }
                if sharesVerticalBarWithTabBar {
                    if !hidesLeadingInRail {
                        ToolbarItem(placement: .topBarTrailing) { leading() }
                            .axisBehavior(.verticalPreferred)
                    }
                    ToolbarItem(placement: .topBarTrailing) { settings() }
                        .axisBehavior(.verticalPreferred)
                    if let mac {
                        ToolbarItem(placement: .topBarTrailing) { mac }
                            .axisBehavior(.verticalPreferred)
                    }
                    ToolbarItem(placement: .topBarTrailing) { trailing() }
                        .axisBehavior(.verticalPreferred)
                } else {
                    if !hidesLeadingInRail {
                        ToolbarItem(placement: .bottomBar) { leading() }
                            .axisBehavior(.verticalPreferred)
                    }
                    ToolbarItem(placement: .topBarTrailing) { settings() }
                        .axisBehavior(.verticalPreferred)
                    if let mac {
                        ToolbarItem(placement: .topBarTrailing) { mac }
                            .axisBehavior(.verticalPreferred)
                    }
                    ToolbarItem(placement: .topBarTrailing) { trailing() }
                        .axisBehavior(.verticalPreferred)
                }
            }
        } else {
            horizontalActions
        }
        #else
        horizontalActions
        #endif
    }

    @ToolbarContentBuilder private var horizontalActions: some ToolbarContent {
        if showsHorizontalBar {
            ToolbarItem(placement: .topBarLeading) { leading() }
            ToolbarItem(placement: .topBarTrailing) { trailing() }
        }
    }
}

#if AGENTGATEWAY_DUO_SDK
@available(iOS 27.1, *)
private struct ChatVerticalBarObserver: UIViewRepresentable {
    let onChange: (Bool) -> Void

    func makeUIView(context: Context) -> Probe {
        Probe()
    }

    func updateUIView(_ view: Probe, context: Context) {
        view.onChange = onChange
        view.report()
    }

    final class Probe: UIView {
        var onChange: ((Bool) -> Void)?
        private var reportedValue: Bool?

        init() {
            super.init(frame: .zero)
            registerForTraitChanges(UITraitCollection.systemTraitsAffectingVerticalBarEdge) {
                (view: Probe, _: UITraitCollection) in view.report()
            }
        }

        required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

        override func didMoveToWindow() {
            super.didMoveToWindow()
            report()
        }

        func report() {
            // Deliver after SwiftUI's update, using this window's current traits.
            DispatchQueue.main.async { [weak self] in
                guard let self, self.window != nil else { return }
                let value = self.traitCollection.verticalBarEdge != .unspecified
                guard value != self.reportedValue else { return }
                self.reportedValue = value
                self.onChange?(value)
            }
        }
    }
}
#endif
