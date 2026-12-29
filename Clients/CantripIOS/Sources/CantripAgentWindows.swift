import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

/// Background windows: the Mac apps agents are using, live, with a way to bring one to the front,
/// open its tab or stop it. The Mac owns every rule (docs/agent-windows.md); nothing here can open
/// a window or act in one. Pictures stay in memory.
struct CantripAgentWindow: Decodable, Equatable, Identifiable {
    let id: UUID
    let app: String
    let title: String
    let tabID: UUID
    let tab: String
    let activity: String
    let waiting: Bool
    /// The app had only the user's own window to offer.
    let shared: Bool

    var name: String { title.isEmpty || title == app ? app : "\(app) — \(title)" }
}

struct CantripAgentWindowsStatus: Decodable, Equatable {
    let enabled: Bool
    let problem: String?
    let windows: [CantripAgentWindow]
}

struct CantripAgentWindowPicture: Decodable {
    let jpeg: String
    let width: Int
    let height: Int

    func image() throws -> UIImage {
        guard let data = Data(base64Encoded: jpeg), data.count <= 8 * 1024 * 1024, let image = UIImage(data: data) else {
            throw CantripRemoteError.invalidResponse
        }
        return image
    }
}

extension CantripRemoteAPI {
    private static let agentWindowsPath = "/api/v1/agent-windows"

    func agentWindows() async throws -> CantripAgentWindowsStatus {
        do { return try await request(path: Self.agentWindowsPath) }
        catch CantripRemoteError.http(let status, _) where status == 404 || status == 405 {
            throw ServerConfigurationError(message: "Update and reopen Cantrip on the Mac to use background windows.")
        }
    }

    func agentWindowPicture(_ id: UUID) async throws -> CantripAgentWindowPicture {
        try await request(path: "\(Self.agentWindowsPath)/\(id.uuidString)/picture")
    }

    func showAgentWindow(_ id: UUID) async throws -> CantripAgentWindowsStatus {
        try await request(path: "\(Self.agentWindowsPath)/\(id.uuidString)/show", method: "POST", body: Data("{}".utf8))
    }

    /// Every window with nil.
    func stopAgentWindow(_ id: UUID?) async throws -> CantripAgentWindowsStatus {
        try await request(path: Self.agentWindowsPath + (id.map { "/\($0.uuidString)" } ?? "") + "/stop", method: "POST", body: Data("{}".utf8))
    }
}

extension CantripRemoteModel {
    /// The tab, agent or Home chat that has a window, in place of whatever is open.
    func openAgentWindowTab(_ id: String) async {
        if id == homeSummary?.id { await selectHome() }
        else if id == CantripFamiliarIdentity.sessionID { await selectFamiliar() }
        else if agents.contains(where: { $0.id == id }) { await selectAgent(id: id) }
        else { await selectSession(id) }
        notificationNavigationID = UUID()
    }
}

/// What the screen shows. It reads only while it is visible.
@MainActor
final class CantripAgentWindowsModel: ObservableObject {
    @Published private(set) var status: CantripAgentWindowsStatus?
    @Published private(set) var images: [UUID: UIImage] = [:]
    /// Why a window has no fresh picture; its last one stays, marked as old.
    @Published private(set) var pictureProblems: [UUID: String] = [:]
    @Published private(set) var busy: Set<UUID> = []
    @Published private(set) var stoppingAll = false
    @Published var error: String?
    /// The one window shown large; nil shows them all.
    @Published var focused: UUID?

    private let remote: CantripRemoteModel
    private let identity: UUID
    /// Moves with every Stop or Show, so a list read before it can't bring a stopped window back.
    private var writes = 0
    /// Set for previews: what it shows is given, not read.
    private let isFixture: Bool

    init(remote: CantripRemoteModel) {
        self.remote = remote
        identity = remote.usageIdentity
        isFixture = false
    }

    #if DEBUG
    init(remote: CantripRemoteModel, fixture: CantripAgentWindowsStatus, images: [UUID: UIImage]) {
        self.remote = remote
        identity = remote.usageIdentity
        isFixture = true
        status = fixture
        self.images = images
    }
    #endif

    var windows: [CantripAgentWindow] { status?.windows ?? [] }
    /// The windows whose pictures are on screen.
    var visible: [CantripAgentWindow] { focused.map { id in windows.filter { $0.id == id } } ?? windows }

    /// The list, then one picture after another: a slow connection never has several on the way.
    func refresh() async {
        guard !isFixture else { return }
        let started = writes
        do {
            let next = try await remote.performHistoryRead { try await $0.agentWindows() }
            try Task.checkCancellation()
            guard started == writes else { return }
            take(next)
            error = nil
        } catch is CancellationError {
            return
        } catch {
            self.error = error.localizedDescription
            return
        }
        guard status?.problem == nil else { return }
        for window in visible {
            guard !Task.isCancelled, remote.usageIdentity == identity else { return }
            do {
                let picture = try await remote.performHistoryRead { try await $0.agentWindowPicture(window.id) }
                guard !Task.isCancelled, windows.contains(where: { $0.id == window.id }) else { continue }
                images[window.id] = try picture.image()
                pictureProblems[window.id] = nil
            } catch is CancellationError {
                return
            } catch {
                if windows.contains(where: { $0.id == window.id }) { pictureProblems[window.id] = error.localizedDescription }
            }
        }
    }

    func show(_ window: CantripAgentWindow) async { await write(window.id) { try await $0.showAgentWindow(window.id) } }
    func stop(_ window: CantripAgentWindow) async { await write(window.id) { try await $0.stopAgentWindow(window.id) } }

    func stopAll() async {
        stoppingAll = true
        await write(nil) { try await $0.stopAgentWindow(nil) }
        stoppingAll = false
    }

    private func write(_ id: UUID?, _ operation: @escaping (CantripRemoteAPI) async throws -> CantripAgentWindowsStatus) async {
        guard remote.usageIdentity == identity else { return }
        writes += 1
        if let id { busy.insert(id) }
        defer { writes += 1; if let id { busy.remove(id) } }
        // Its own request, so Stop never waits behind another change.
        do { take(try await remote.performIndependentWrite(operation)); error = nil }
        catch is CancellationError {}
        catch { self.error = error.localizedDescription }
    }

    private func take(_ next: CantripAgentWindowsStatus) {
        if status != next { status = next }
        let ids = Set(next.windows.map(\.id))
        images = images.filter { ids.contains($0.key) }
        pictureProblems = pictureProblems.filter { ids.contains($0.key) }
        if let focused, !ids.contains(focused) { self.focused = nil }
        if remote.agentWindowCount != ids.count { remote.agentWindowCount = ids.count }
    }
}

struct CantripAgentWindowsView: View {
    static let title = "Background Windows"

    @ObservedObject var remote: CantripRemoteModel
    let openTab: (String) -> Void
    /// Inside Settings, whose Back leaves the page.
    var embedded = false
    @StateObject private var model: CantripAgentWindowsModel
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.dismiss) private var dismiss

    init(remote: CantripRemoteModel, embedded: Bool = false, model: CantripAgentWindowsModel? = nil, openTab: @escaping (String) -> Void) {
        self.remote = remote
        self.embedded = embedded
        self.openTab = openTab
        _model = StateObject(wrappedValue: model ?? CantripAgentWindowsModel(remote: remote))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                if let error = model.error {
                    Label(error, systemImage: "exclamationmark.triangle").foregroundStyle(.orange)
                }
                if let problem = model.status?.problem {
                    Label(problem, systemImage: "lock.display").foregroundStyle(.orange)
                        .accessibilityIdentifier("agentWindows.problem")
                }
                if model.windows.isEmpty { empty } else { windows }
            }
            .padding()
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .navigationTitle(Self.title)
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            if !embedded { ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } } }
            if model.windows.count > 1 {
                ToolbarItem(placement: .primaryAction) {
                    Button("Stop All", role: .destructive) { Task { await model.stopAll() } }
                        .disabled(model.stoppingAll)
                        .accessibilityIdentifier("agentWindows.stopAll")
                }
            }
        }
        .task(id: scenePhase == .background) {
            guard scenePhase != .background else { return }
            while !Task.isCancelled {
                await model.refresh()
                do { try await Task.sleep(for: .seconds(1)) } // check:allow-timer: live pictures while this screen is open
                catch { return }
            }
        }
        .onChange(of: remote.usageIdentity) { _, _ in dismiss() }
    }

    @ViewBuilder private var empty: some View {
        if let status = model.status {
            ContentUnavailableView {
                Label(status.enabled ? "No Background Windows" : "Background Windows Are Off", systemImage: "macwindow.on.rectangle")
            } description: {
                Text(status.enabled
                     ? "When an agent uses an app on \(remote.macName), its window shows here live. Ask in a tab, for example: “Open Notes and find my packing list.”"
                     : "On \(remote.macName), turn on “Let agents use Mac apps in background windows” in Cantrip's settings, under View Mac. It can only be turned on there.")
            }
            .frame(maxWidth: .infinity, minHeight: 320)
            .accessibilityIdentifier(status.enabled ? "agentWindows.empty" : "agentWindows.off")
        } else if model.error == nil {
            ProgressView().frame(maxWidth: .infinity, minHeight: 200)
        }
    }

    @ViewBuilder private var windows: some View {
        if let focused = model.focused, model.windows.count > 1 {
            switcher(focused)
        }
        LazyVGrid(columns: [GridItem(.adaptive(minimum: model.focused == nil ? 280 : 1_000, maximum: .infinity), spacing: 14, alignment: .top)],
                  alignment: .leading, spacing: 14) {
            ForEach(model.visible) { window in
                CantripAgentWindowCard(
                    window: window, image: model.images[window.id], problem: model.pictureProblems[window.id],
                    large: model.focused == window.id, busy: model.busy.contains(window.id) || model.stoppingAll,
                    onFocus: { model.focused = model.focused == window.id ? nil : window.id },
                    onShow: { Task { await model.show(window) } },
                    onOpenTab: { dismiss(); openTab(window.tabID.uuidString) },
                    onStop: { Task { await model.stop(window) } }
                )
            }
        }
        Text("Stop takes the window from the agent and leaves it open. Pictures aren't saved.")
            .font(.footnote).foregroundStyle(.secondary)
    }

    private func switcher(_ focused: UUID) -> some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                Button("All") { model.focused = nil }.buttonStyle(.bordered)
                ForEach(model.windows) { window in
                    Button(window.app) { model.focused = window.id }
                        .buttonStyle(.bordered)
                        .tint(window.id == focused ? .accentColor : .secondary)
                        .accessibilityAddTraits(window.id == focused ? .isSelected : [])
                }
            }
        }
        .cantripSwipeExempt()
    }
}

struct CantripAgentWindowCard: View {
    let window: CantripAgentWindow
    let image: UIImage?
    let problem: String?
    let large: Bool
    let busy: Bool
    let onFocus: () -> Void
    let onShow: () -> Void
    let onOpenTab: () -> Void
    let onStop: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button(action: onFocus) { picture }
                .buttonStyle(.plain)
                .accessibilityLabel("Live picture of \(window.name)")
                .accessibilityHint(large ? "Shows all windows" : "Shows this window larger")
            VStack(alignment: .leading, spacing: 3) {
                Text(window.name).font(.headline).lineLimit(1)
                Text(window.tab).font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                Label(window.activity, systemImage: window.waiting ? "questionmark.circle.fill" : "cursorarrow.rays")
                    .font(.subheadline)
                    .foregroundStyle(window.waiting ? CantripHomeTheme.workingAmber : Color.secondary)
                    .lineLimit(2)
                if window.shared {
                    Text("This is your own window: the agent shares it with you.").font(.footnote).foregroundStyle(.secondary)
                }
            }
            .accessibilityElement(children: .combine)
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { actions }
                VStack(alignment: .leading, spacing: 8) { actions }
            }
            .buttonStyle(.bordered)
            #if os(iOS)
            .controlSize(.large)
            .font(.subheadline.weight(.medium))
            #endif
            .disabled(busy)
        }
        .padding(12)
        .background(CantripHomeTheme.elevatedSurface, in: RoundedRectangle(cornerRadius: 14, style: .continuous))
        .overlay(RoundedRectangle(cornerRadius: 14, style: .continuous)
            .strokeBorder(window.waiting ? CantripHomeTheme.workingAmber.opacity(0.6) : CantripHomeTheme.cardBorder))
        .environment(\.colorScheme, .dark)
        .accessibilityIdentifier("agentWindows.window")
    }

    @ViewBuilder private var actions: some View {
        Button(window.waiting ? "Answer in Tab" : "Open Tab", action: onOpenTab)
        Button("Show on Mac", action: onShow)
        Button("Stop", role: .destructive, action: onStop)
    }

    /// The window's own shape when it's shown larger, and never so tall that its buttons leave the screen.
    private var shape: CGFloat { large ? image.map { $0.size.width / max($0.size.height, 1) } ?? 1.5 : 1.5 }

    private var picture: some View {
        ZStack {
            CantripHomeTheme.canvasBackground
            if let image {
                Image(uiImage: image).resizable().scaledToFit().opacity(problem == nil ? 1 : 0.45)
            } else if problem == nil {
                ProgressView()
            }
            if let problem {
                Text(problem).font(.footnote).multilineTextAlignment(.center).padding(10)
                    .background(.black.opacity(0.7), in: RoundedRectangle(cornerRadius: 8)).padding()
            }
        }
        .frame(maxWidth: .infinity)
        .aspectRatio(shape, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .frame(maxWidth: large ? 460 * shape : .infinity)
        .frame(maxWidth: .infinity)
        .contentShape(Rectangle())
    }
}

/// One line above the composer while agents use windows: it opens the live pictures.
struct CantripAgentWindowsStrip: View {
    let count: Int
    let open: () -> Void

    static func label(_ count: Int) -> String { count == 1 ? "1 background window" : "\(count) background windows" }

    var body: some View {
        Button(action: open) {
            HStack(spacing: 8) {
                Image(systemName: "macwindow.on.rectangle").foregroundStyle(CantripHomeTheme.workingAmber)
                Text(Self.label(count))
                Spacer(minLength: 8)
                Text("Watch").foregroundStyle(CantripHomeTheme.accentSky)
            }
            .font(.subheadline.weight(.medium))
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: 44)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.label(count))
        .accessibilityHint("Shows them live")
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("agentWindows.strip")
    }
}

#if DEBUG
/// The screen with drawn sample windows (`windows`, `one`, `empty`, `off` or `locked`), for previews
/// and `Scripts/cantrip-verify`.
struct CantripAgentWindowsFixtureScreen: View {
    private let remote: CantripRemoteModel
    private let model: CantripAgentWindowsModel

    @MainActor init(screen: String, remote: CantripRemoteModel) {
        func window(_ digit: String, _ app: String, _ title: String, _ tab: String, _ activity: String, waiting: Bool = false, shared: Bool = false) -> CantripAgentWindow {
            CantripAgentWindow(id: UUID(uuidString: "\(digit)0000000-0000-4000-8000-000000000000")!, app: app, title: title, tabID: UUID(),
                               tab: tab, activity: activity, waiting: waiting, shared: shared)
        }
        let all = [window("1", "Notes", "Packing list", "Plan the trip", "Reading the window"),
                   window("2", "Calendar", "Calendar", "Find a free evening", "Waiting for your answer", waiting: true, shared: true),
                   window("3", "Calculator", "Calculator", "Split the bill", "Pressed “Equals”")]
        let windows = screen == "windows" || screen == "locked" ? all : screen == "one" ? [all[0]] : []
        let status = CantripAgentWindowsStatus(enabled: screen != "off", problem: screen == "locked" ? "The Mac is locked. Background windows work while it's unlocked." : nil, windows: windows)
        self.remote = remote
        model = CantripAgentWindowsModel(remote: remote, fixture: status,
                                         images: Dictionary(uniqueKeysWithValues: windows.map { ($0.id, Self.drawing($0)) }))
        if screen == "one" { model.focused = all[0].id }
    }

    var body: some View {
        NavigationStack { CantripAgentWindowsView(remote: remote, model: model) { _ in } }
    }

    @MainActor private static func drawing(_ window: CantripAgentWindow) -> UIImage {
        let view = VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 8) {
                ForEach([Color.red, .yellow, .green], id: \.self) { Circle().fill($0).frame(width: 12, height: 12) }
                Text(window.title).font(.headline).padding(.leading, 8)
            }
            Divider()
            ForEach(["Sample line one", "Sample line two", "Sample line three"], id: \.self) { Text($0) }
            Spacer()
        }
        .padding(18)
        .frame(width: 600, height: 420, alignment: .topLeading)
        .foregroundStyle(.black)
        .background(.white)
        .environment(\.colorScheme, .light)
        #if canImport(UIKit)
        return ImageRenderer(content: view).uiImage ?? UIImage()
        #else
        return ImageRenderer(content: view).nsImage ?? UIImage()
        #endif
    }
}

#Preview("Background windows") { CantripAgentWindowsFixtureScreen(screen: "windows", remote: CantripRemoteModel()) }
#endif
