import SwiftUI
import MarkdownUI

struct ChatComposer<Leading: View, Message: View, Trailing: View, Accessory: View>: View {
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var message: () -> Message
    @ViewBuilder var trailing: () -> Trailing
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        VStack(spacing: 0) {
            accessory()
            HStack(alignment: .bottom, spacing: 4) {
                leading()
                message()
                trailing()
            }
            .fixedSize(horizontal: false, vertical: true)
            .padding(.horizontal, 4)
            .padding(.vertical, 2)
        }
        .buttonStyle(.plain)
        .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 12))
        .accessibilityIdentifier("chat.composer")
    }
}

extension ChatComposer where Accessory == EmptyView {
    init(
        @ViewBuilder leading: @escaping () -> Leading,
        @ViewBuilder message: @escaping () -> Message,
        @ViewBuilder trailing: @escaping () -> Trailing
    ) {
        self.init(leading: leading, message: message, trailing: trailing, accessory: { EmptyView() })
    }
}

struct ChatTabsButton: View {
    let isEnabled: Bool
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            Image(systemName: "rectangle.stack")
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
        }
        .disabled(!isEnabled)
        .accessibilityLabel("Tabs")
        .accessibilityHint("Shows your Cantrip sessions")
        .accessibilityIdentifier("chat.tabs")
    }
}

/// A Menu whose items are rebuilt only when `state` changes. Rebuilding an open
/// menu scrolls it back to the top, and Cantrip polling re-renders the chat every
/// few seconds. Use with `.equatable()`, and put everything the items read into `state`.
struct StableMenu<State: Equatable, Content: View, MenuLabel: View>: View, Equatable {
    let state: State
    @ViewBuilder let content: () -> Content
    @ViewBuilder let label: () -> MenuLabel

    static func == (lhs: Self, rhs: Self) -> Bool { lhs.state == rhs.state }

    var body: some View {
        Menu(content: content, label: label)
    }
}

struct ChatMenuIcon: View {
    var isPaused = false
    var systemName = "line.3.horizontal"

    var body: some View {
        Image(systemName: systemName)
            .foregroundStyle(.white)
            .chatBarItemFrame()
            .overlay(alignment: .bottomTrailing) {
                if isPaused {
                    Image(systemName: "pause.circle.fill")
                        .symbolRenderingMode(.palette)
                        .foregroundStyle(.black, .orange)
                        .font(.system(size: 14))
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
    }
}

/// The unfolded iPhone Duo's rail when the system's bar runs along the top (upright): the same one
/// navigation bar the system's vertical bar holds in the other poses, drawn by the app on the bar
/// material beside the chat and low, within reach of the thumb. Always open; unfolded it holds only
/// actions (Home's sections are in the sidebar).
struct CantripDuoAppRail: View {
    static let width: CGFloat = 64
    /// Where the rail's leading edge line starts, from the top of the screen.
    var dividerTop: CGFloat = 0
    let items: CantripDuoBarItems

    var body: some View {
        VStack(spacing: 0) {
            Spacer(minLength: 8)
            bar
        }
        .buttonStyle(.plain)
        // A fixed-width column, like the header's actions: icons stop growing at xxxLarge.
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.vertical, 12)
        .frame(width: Self.width)
        .frame(maxHeight: .infinity)
        .background(.bar, ignoresSafeAreaEdges: .all)
        .overlay(alignment: .leading) {
            Divider().padding(.top, dividerTop).ignoresSafeArea()
        }
        .ignoresSafeArea(.keyboard)
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Navigation")
        .accessibilityIdentifier("duo.rail")
    }

    var bar: some View {
        VStack(spacing: 6) {
            items.leading
            items.settings
            items.mac
            items.menu
        }
        .padding(.vertical, 6)
        .padding(.horizontal, 4)
        .glassEffect(.regular.interactive(), in: Capsule())
    }
}

/// The unfolded iPhone Duo rail's sidebar toggle. Closed, it carries the tabs button's count,
/// since it takes that button's place.
struct CantripDuoSidebarToggle: View {
    let isOpen: Bool
    var workingCount = 0
    var inputCount = 0
    var waitingCount = 0
    let onToggle: () -> Void

    var body: some View {
        Button(action: onToggle) {
            Image(systemName: "sidebar.left")
                .symbolVariant(isOpen ? .fill : .none)
                .chatBarItemFrame()
                .overlay(alignment: .topTrailing) {
                    if !isOpen { CantripTabsBadge(workingCount: workingCount, inputCount: inputCount, waitingCount: waitingCount) }
                }
                .contentShape(Rectangle())
        }
        .accessibilityLabel(isOpen ? "Hide Sidebar" : "Show Sidebar")
        .accessibilityValue(isOpen ? "" : CantripTabsBadge.accessibilityValue(workingCount: workingCount,
                                                                             inputCount: inputCount,
                                                                             waitingCount: waitingCount))
        .accessibilityIdentifier("duo.rail.sidebar")
    }
}

struct ChatSettingsButton: View {
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            Image(systemName: "gearshape")
                .chatBarItemFrame()
                .contentShape(Rectangle())
        }
        .accessibilityLabel("Settings")
        .accessibilityIdentifier("chat.settings")
    }
}

/// Opens View Mac: the Mac's screen, full screen.
struct CantripViewMacButton: View {
    @Environment(\.chatHeaderGlassAction) var inGlass
    let onOpen: () -> Void

    var body: some View {
        Button(action: onOpen) {
            if inGlass {
                Image(systemName: "display")
                    .font(.system(size: 17, weight: .semibold))
                    .foregroundStyle(.white)
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
            } else {
                // Styled like the settings gear beside it.
                Image(systemName: "display")
                    .chatBarItemFrame()
                    .contentShape(Rectangle())
            }
        }
        .accessibilityLabel("View Mac")
        .accessibilityHint("Shows your Mac's screen, full screen")
        .accessibilityIdentifier("chat.viewMac")
    }
}

enum ChatHeaderMetrics {
    /// A status band shorter than this keeps the header below it.
    static let minimumStatusBand: CGFloat = 44
    /// Room kept free at each end of a header in the status band: the clock and camera ring sit at
    /// the trailing end (the title stays centered, so the leading end matches).
    static let statusBandReserve: CGFloat = 76
    static let statusBandNudge: CGFloat = 12
}

enum ChatHeaderStyle {
    /// Title row plus a connection, usage and delivery row on an opaque bar.
    case standard
    /// Cantrip Remote: one 48pt bar row with side actions around a centered title.
    case compact
    /// Cantrip Home: a large Muse-style mascot between floating glass actions.
    case mascot
    /// A project tab inside Home: "‹ Home" pill, centered title and state, glass menu.
    case tab
    /// iPhone Duo's sidebar layout: the Mac Home window's toolbar, title and state leading, actions trailing.
    case sidebar
}

struct ChatHeader<Title: View, Connection: View, Lane: View, Usage: View, Delivery: View,
                  Settings: View, Leading: View, Trailing: View>: View {
    @Environment(\.chatDisplayTraits) var displayTraits
    @Environment(\.dynamicTypeSize) var dynamicTypeSize
    @State var tabLeadingWidth: CGFloat = 96
    @State var tabTrailingWidth: CGFloat = 44
    @State var tabHeaderWidth: CGFloat = 393
    var style = ChatHeaderStyle.standard
    /// The iPhone Duo's one navigation bar (`CantripDuoVerticalBar`) holds the actions, so the
    /// header adds none to the system's vertical bar.
    var usesDuoBar = false
    /// The unfolded iPhone Duo's app-drawn rail (upright) holds the actions instead of the header.
    var actionsInRail = false
    /// The status bar's height when the header sits in its band (unfolded upright): the header is
    /// that tall, its row centered, and clear of the clock and camera ring at the trailing end.
    var statusBand: CGFloat? = nil
    /// View Mac, beside the menu (in the vertical bar or the rail when those hold the actions).
    var mac: AnyView? = nil
    /// Collapsible Inspector toggle (Concept 2), placed cleanly beside the trailing menu.
    var inspector: AnyView? = nil
    @ViewBuilder var title: () -> Title
    @ViewBuilder var connection: () -> Connection
    @ViewBuilder var lane: () -> Lane
    @ViewBuilder var usage: () -> Usage
    @ViewBuilder var delivery: () -> Delivery
    @ViewBuilder var settings: () -> Settings
    @ViewBuilder var leading: () -> Leading
    @ViewBuilder var trailing: () -> Trailing

    var actionsElsewhere: Bool { displayTraits.placesActionsInVerticalBar || actionsInRail }

    var body: some View {
        VStack(spacing: 0) {
            switch style {
            case .mascot:
                ZStack(alignment: .top) {
                    title().frame(maxWidth: .infinity)
                    floatingActions
                }
            case .tab:
                tabRow
            case .sidebar:
                HStack(spacing: 6) {
                    title().frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
                    delivery()
                    // On the unfolded iPhone Duo these are in the rail.
                    if !actionsElsewhere {
                        inspector
                        settings()
                        mac
                        trailing().frame(width: 44, height: 44)
                    }
                }
                .padding(.trailing, statusBand == nil ? 0 : ChatHeaderMetrics.statusBandReserve - 12)
                .frame(minHeight: 48)
            case .compact:
                HStack(spacing: 8) {
                    if !actionsElsewhere {
                        leading().frame(width: 44, height: 44)
                    }
                    title().frame(maxWidth: .infinity, minHeight: 44)
                    if !actionsElsewhere {
                        inspector
                        mac
                        trailing().frame(width: 44, height: 44)
                    }
                }
                .frame(minHeight: 44)
            case .standard:
                HStack(spacing: 8) {
                    if !actionsElsewhere {
                        leading().frame(width: 44, height: 44)
                    }
                    title().frame(maxWidth: .infinity, minHeight: 44)
                    if !actionsElsewhere {
                        mac
                        trailing().frame(width: 44, height: 44)
                    }
                }
                HStack(alignment: .center, spacing: 2) {
                    connection()
                    lane()
                    usage()
                    delivery()
                }
            }
        }
        .buttonStyle(.plain)
        .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
        .padding(.horizontal, 12)
        // In the status band the row sits a little low, level with the clock beside the camera ring.
        .padding(.top, statusBand != nil ? ChatHeaderMetrics.statusBandNudge : style == .standard ? 8 : 2)
        .padding(.bottom, statusBand != nil ? 0 : style == .mascot ? 6 : style == .compact || style == .tab ? 2 : 4)
        .frame(height: statusBand)
        .frame(maxWidth: .infinity)
        .background(style == .mascot ? AnyShapeStyle(Color.clear) : AnyShapeStyle(CantripHomeTheme.canvasBackground),
                    ignoresSafeAreaEdges: .top)
        .overlay(alignment: .bottom) {
            if style != .mascot {
                Rectangle().fill(CantripHomeTheme.hairline).frame(height: 1)
            }
        }
        .background { if style == .mascot { CantripMascotHeaderFade() } }
        .accessibilityIdentifier("chat.header")
        .modifier(ChatNavigationActions(
            sharesVerticalBarWithTabBar: style == .mascot,
            usesDuoBar: usesDuoBar, mac: mac,
            leading: leading, settings: settings, trailing: trailing
        ))
        // Unfolding adds the sidebar toggle and model settings above the bar's items; the system
        // keeps the existing items' slots but draws them empty. A fresh toolbar per layout (and per
        // item set: View Mac shows only with a Mac) fixes it.
        .id([AnyHashable(ChatToolbarLayout(traits: displayTraits)), AnyHashable(mac != nil)])
    }

    /// The title stays centered on the screen and clear of the wider of the two side controls.
    var tabRow: some View {
        let inset = statusBand != nil ? ChatHeaderMetrics.statusBandReserve - 12
            : actionsElsewhere ? 0 : max(tabLeadingWidth, tabTrailingWidth, 44) + 8
        return ZStack {
            title()
                .frame(maxWidth: .infinity, minHeight: 44)
                .padding(.horizontal, inset)
            if !actionsElsewhere {
                HStack(spacing: 8) {
                    leading()
                        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabLeadingWidth = $0 }
                    Spacer(minLength: 0)
                    HStack(spacing: 8) {
                        if let inspector { glassAction(inspector) }
                        if let mac { glassAction(mac) }
                        glassAction(trailing())
                    }
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabTrailingWidth = $0 }
                }
            }
        }
        .frame(minHeight: 48)
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tabHeaderWidth = $0 }
        .environment(\.cantripCompactBackPill, tabHeaderWidth < 340 || dynamicTypeSize > .xLarge)
    }

    @ViewBuilder var floatingActions: some View {
        if !actionsElsewhere {
            HStack(alignment: .top, spacing: 8) {
                glassAction(leading())
                Spacer(minLength: 0)
                if let mac { glassAction(mac) }
                glassAction(trailing())
            }
        }
    }

    func glassAction<Content: View>(_ content: Content) -> some View {
        content
            .environment(\.chatHeaderGlassAction, true)
            .frame(width: 44, height: 44)
            .glassEffect(.regular.interactive(), in: Circle())
    }
}

struct ChatConnectionIndicator: View {
    let host: String
    let isConnected: Bool
    var statusOverride: String? = nil
    var onOpen: () -> Void = {}
    @State var showDetails = false

    var status: String { statusOverride ?? (isConnected ? "Connected" : "Disconnected") }

    var body: some View {
        Button {
            onOpen()
            showDetails = true
        } label: {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 4) {
                    statusDot
                    Text(host)
                        .font(.caption2)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .frame(minWidth: 60, maxWidth: .infinity, alignment: .leading)
                }
                .padding(.horizontal, 4)
                HStack(spacing: 4) {
                    Image(systemName: "desktopcomputer")
                        .font(.system(size: 12))
                    statusDot
                }
                .frame(width: 44)
            }
            .foregroundStyle(.secondary)
            .frame(minWidth: 44, maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("chat.connection")
        .accessibilityLabel("Cantrip server")
        .accessibilityValue("\(status), \(host)")
        .accessibilityHint("Shows the full server name and connection status")
        .popover(isPresented: $showDetails) {
            VStack(alignment: .leading, spacing: 8) {
                Text(host).font(.headline).textSelection(.enabled)
                Label(status, systemImage: isConnected ? "checkmark.circle" : "exclamationmark.circle")
                    .foregroundStyle(isConnected ? Color.green : Color.secondary)
            }
            .padding()
            .presentationCompactAdaptation(.popover)
        }
    }

    var statusDot: some View {
        Circle()
            .fill(isConnected ? Color.green : Color.gray)
            .frame(width: 8, height: 8)
    }
}

struct ChatHeaderTitle: View {
    let title: String
    let isLocked: Bool
    let isWorking: Bool
    var isLocalPrivate = false

    var body: some View {
        HStack(spacing: 4) {
            if isLocked { Image(systemName: isLocalPrivate ? "lock.shield.fill" : "lock.fill") }
            Text(title).lineLimit(1).truncationMode(.tail)
            if isWorking {
                ThinkingView(size: 18, isLocalPrivate: isLocalPrivate).fixedSize().accessibilityHidden(true)
            }
        }
        .font(.headline)
        .foregroundStyle(.primary)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue([isLocalPrivate ? "Self-hosted, saved" : isLocked ? "Locked" : nil, isWorking ? "Working" : nil]
            .compactMap { $0 }.joined(separator: ", "))
        .accessibilityIdentifier("chat.header.title")
    }
}

struct ChatHeaderIcon: View {
    @Environment(\.chatHeaderGlassAction) var inGlass
    @Environment(\.cantripSystemBarItem) var inSystemBar
    let systemName: String

    var body: some View {
        if inSystemBar {
            // The system's vertical bar draws its own item backing.
            Image(systemName: systemName)
        } else if inGlass {
            Image(systemName: systemName)
                .font(.system(size: 17, weight: .semibold))
        } else {
            Image(systemName: systemName)
                .font(.system(size: 12, weight: .semibold))
                .imageScale(.medium)
                .frame(width: 16, height: 16)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(.tint.opacity(0.12), in: Capsule())
        }
    }
}

extension EnvironmentValues {
    /// Set inside Cantrip Home's glass circles, which already provide the icon's backing.
    @Entry var chatHeaderGlassAction = false
    /// Set on the iPhone Duo bar's items in the system's vertical bar, which sizes, spaces and backs
    /// its own items: no 44 pt frames (they spread the bar), no icon capsules.
    @Entry var cantripSystemBarItem = false
}

extension View {
    /// The 44 pt touch target, except in the system's vertical bar (`cantripSystemBarItem`).
    func chatBarItemFrame() -> some View { modifier(ChatBarItemFrame()) }
}

struct ChatBarItemFrame: ViewModifier {
    @Environment(\.cantripSystemBarItem) var inSystemBar

    @ViewBuilder func body(content: Content) -> some View {
        if inSystemBar { content } else { content.frame(width: 44, height: 44) }
    }
}

struct ExecutionLaneBadge: View {
    let lane: ExecutionLane
    var iconOnly = false

    var tint: Color {
        switch lane {
        case .copilot: .orange
        case .local: .green
        case .cantrip: .cyan
        case .home: .purple
        }
    }

    var body: some View {
        if iconOnly {
            ChatHeaderIcon(systemName: lane.systemImage)
                .foregroundStyle(tint)
                .tint(tint)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
                .accessibilityLabel(lane.title)
        } else {
            Label(lane.badgeTitle, systemImage: lane.systemImage)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(tint)
                .padding(.horizontal, 7)
                .padding(.vertical, 3)
                .background(
                    tint.opacity(0.12),
                    in: Capsule()
                )
        }
    }
}

struct ExecutionLanePicker: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    var centeredTitle: String?
    var mascotMood: CantripMascotMood?

    init(
        env: HermesEnv,
        remote: CantripRemoteModel,
        centeredTitle: String? = nil,
        mascotMood: CantripMascotMood? = nil
    ) {
        self.env = env
        self.remote = remote
        self.centeredTitle = centeredTitle
        self.mascotMood = mascotMood
    }

    var body: some View {
        if env.selectableLanes.count == 1 {
            currentLabel
        } else {
            laneMenu
        }
    }

    var laneMenu: some View {
        Menu {
            ForEach(env.selectableLanes) { lane in
                Button {
                    env.select(lane)
                } label: {
                    Label(
                        pickerTitle(lane),
                        systemImage: lane == env.executionLane.pickerLane
                            ? "checkmark.circle.fill"
                            : lane.systemImage
                    )
                }
                .disabled(!env.isAvailable(lane))
            }
        } label: {
            currentLabel
        }
        .menuIndicator(.hidden)
        .accessibilityHint("Switches between available backends")
        .accessibilityIdentifier("execution-lane-picker")
    }

    @ViewBuilder var currentLabel: some View {
        if let centeredTitle, let mascotMood {
            CantripMascotHeaderTitle(
                title: centeredTitle,
                isConnected: remote.isConnected,
                mood: mascotMood
            )
        } else if let centeredTitle {
            CantripCenteredHeaderTitle(
                title: centeredTitle,
                isConnected: remote.isConnected
            )
        } else {
            ExecutionLaneBadge(lane: env.executionLane, iconOnly: true)
        }
    }

    func pickerTitle(_ lane: ExecutionLane) -> String {
        switch lane {
        case .local where !env.isAvailable(.local):
            "\(lane.title) · Not configured"
        case .home where remote.isConnected:
            "\(lane.title) · Connected"
        case .home where !remote.isConfigured:
            "\(lane.title) · Set up"
        default:
            lane.title
        }
    }
}

/// Working status lives only in the status row above the composer, not here.
struct CantripCenteredHeaderTitle: View {
    let title: String
    let isConnected: Bool

    var body: some View {
        Text(title)
            .font(.headline)
            .foregroundStyle(.primary)
            .lineLimit(1)
            .overlay(alignment: .trailing) {
                Circle()
                    .fill(isConnected ? Color.green : Color.gray)
                    .frame(width: 6, height: 6)
                    .offset(x: 12)
            }
            .dynamicTypeSize(...DynamicTypeSize.large)
        .frame(minHeight: 44)
        .contentShape(Rectangle())
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(title)
        .accessibilityValue(isConnected ? "Connected" : "Disconnected")
        .accessibilityIdentifier("cantrip.header.title")
    }
}

/// The active mascot's `.thinking` pose rendered cleanly without any background fill, circle,
/// border, or shadow — used instead of the waveform, which is for listening/speaking (audio).
struct ThinkingView: View {
    @AppStorage(CantripMascotOutfit.storageKey) private var outfit: CantripMascotOutfit = .luma
    var size: CGFloat = 28
    var color: Color = .accentColor
    var isLocalPrivate: Bool = false
    var frameTime: TimeInterval? = nil

    var body: some View {
        CantripMascotView(
            mood: .thinking,
            outfit: outfit,
            size: size,
            frameTime: frameTime,
            isLocalPrivate: isLocalPrivate,
            showsBackground: false
        )
        .accessibilityIdentifier("cantrip.thinking.mascot")
    }
}

/// A row of bars that wave while `active` (voice "talking back"); flat otherwise.
/// Parameterized so it works both small (input bar) and large (voice mode).
struct WaveformView: View {
    var active: Bool
    var color: Color = .accentColor
    var barCount = 5
    var barWidth: CGFloat = 3.5
    var spacing: CGFloat = 3
    var minHeight: CGFloat = 6
    var maxHeight: CGFloat = 24

    var body: some View {
        TimelineView(.animation(minimumInterval: 1.0 / 30.0, paused: !active)) { timeline in
            let t = timeline.date.timeIntervalSinceReferenceDate
            HStack(spacing: spacing) {
                ForEach(0..<barCount, id: \.self) { i in
                    let amp = active ? (sin(t * 7 + Double(i) * 0.9) * 0.5 + 0.5) : 0.18
                    Capsule().fill(color)
                        .frame(width: barWidth, height: minHeight + amp * (maxHeight - minHeight))
                }
            }
        }
    }
}

