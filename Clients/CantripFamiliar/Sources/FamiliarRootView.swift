import SwiftUI

/// Adaptive root shell for Familiar:
/// - Unpaired: clean onboarding card to pair with a Cantrip Mac
/// - Compact (iPhone / folded Duo): 3-tab consumer layout (Today, Spaces, Chat)
/// - Regular / Unfolded Duo: side-by-side persistent navigation column + content area
/// - Launching a Space opens it full screen with top-left Back navigation
struct FamiliarRootView: View {
    @ObservedObject var env: HermesEnv
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var store: FamiliarStore

    @Environment(\.horizontalSizeClass) private var horizontalSizeClass

    private var usesSidebarLayout: Bool {
        horizontalSizeClass == .regular
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            if !remote.isConfigured {
                onboardingView
            } else if let openSpaceID = store.activeSpaceID {
                FamiliarSpaceRunnerView(store: store, remote: remote, spaceID: openSpaceID)
                    .transition(.move(edge: .trailing).combined(with: .opacity))
            } else if usesSidebarLayout {
                regularSplitLayout
            } else {
                compactTabLayout
            }

            if let toast = store.toastMessage {
                Text(toast)
                    .font(.subheadline.weight(.medium))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 10)
                    .background(.ultraThinMaterial, in: Capsule())
                    .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 1))
                    .padding(.bottom, store.activeSpaceID == nil && !usesSidebarLayout ? 68 : 20)
                    .transition(.move(edge: .bottom).combined(with: .opacity))
            }
        }
        .animation(.easeInOut(duration: 0.2), value: store.activeSpaceID)
        .animation(.easeInOut(duration: 0.2), value: store.toastMessage)
        .sheet(isPresented: $store.showingSettings) {
            FamiliarSettingsView(env: env, remote: remote, store: store)
        }
        .fullScreenCover(isPresented: $store.showingVoiceMode) {
            FamiliarVoiceView(store: store, remote: remote) {
                store.showingVoiceMode = false
            }
        }
    }

    // MARK: - Compact iPhone / Folded Duo

    private var compactTabLayout: some View {
        TabView(selection: $store.selectedTab) {
            FamiliarTodayView(store: store, remote: remote)
                .tabItem { Label(FamiliarTab.today.title, systemImage: FamiliarTab.today.symbol) }
                .tag(FamiliarTab.today)
                .badge(store.suggestions.count)

            FamiliarSpacesView(store: store, remote: remote)
                .tabItem { Label(FamiliarTab.spaces.title, systemImage: FamiliarTab.spaces.symbol) }
                .tag(FamiliarTab.spaces)

            FamiliarChatView(store: store, remote: remote)
                .tabItem { Label(FamiliarTab.chat.title, systemImage: FamiliarTab.chat.symbol) }
                .tag(FamiliarTab.chat)
        }
        .tint(Color(red: 0.96, green: 0.76, blue: 0.42))
    }

    // MARK: - Regular / Unfolded iPhone Duo / iPad

    private var regularSplitLayout: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 8) {
                    Image(systemName: "sparkles")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                    Text("Familiar")
                        .font(.system(size: 18, weight: .bold, design: .rounded))
                        .foregroundStyle(.white)
                    Spacer()
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 14)

                ForEach(FamiliarTab.allCases) { tab in
                    Button {
                        store.selectedTab = tab
                    } label: {
                        HStack(spacing: 10) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 15, weight: .semibold))
                                .frame(width: 22)
                            Text(tab.title)
                                .font(.system(size: 15, weight: .medium))
                            Spacer()
                            if tab == .today && !store.suggestions.isEmpty {
                                Text("\(store.suggestions.count)")
                                    .font(.caption2.weight(.bold))
                                    .padding(.horizontal, 7)
                                    .padding(.vertical, 2)
                                    .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
                                    .foregroundStyle(.black)
                            }
                        }
                        .foregroundStyle(store.selectedTab == tab ? .white : .secondary)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 10)
                        .background(
                            RoundedRectangle(cornerRadius: 12, style: .continuous)
                                .fill(store.selectedTab == tab ? Color.white.opacity(0.11) : Color.clear)
                        )
                    }
                    .buttonStyle(.plain)
                    .padding(.horizontal, 8)
                }

                if !store.pinnedSpaces.isEmpty {
                    Divider().overlay(Color.white.opacity(0.08)).padding(.vertical, 8)
                    Text("PINNED SPACES")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 16)
                        .padding(.bottom, 2)

                    ScrollView {
                        VStack(spacing: 4) {
                            ForEach(store.pinnedSpaces) { space in
                                Button {
                                    store.openSpace(id: space.id)
                                } label: {
                                    HStack(spacing: 9) {
                                        Image(systemName: space.symbol)
                                            .font(.system(size: 14, weight: .semibold))
                                            .foregroundStyle(Color(hex: space.accent) ?? .accentColor)
                                            .frame(width: 20)
                                        Text(space.name)
                                            .font(.subheadline)
                                            .foregroundStyle(.white.opacity(0.9))
                                            .lineLimit(1)
                                        Spacer()
                                    }
                                    .padding(.horizontal, 12)
                                    .padding(.vertical, 8)
                                }
                                .buttonStyle(.plain)
                            }
                        }
                        .padding(.horizontal, 8)
                    }
                }

                Spacer()

                Button {
                    store.showingSettings = true
                } label: {
                    Label("Settings", systemImage: "gearshape")
                        .font(.subheadline.weight(.medium))
                        .foregroundStyle(.secondary)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 16)
                        .padding(.vertical, 12)
                }
                .buttonStyle(.plain)
            }
            .frame(width: 224)
            .background(Color(red: 0.07, green: 0.078, blue: 0.115))

            Divider().overlay(Color.white.opacity(0.08))

            Group {
                switch store.selectedTab {
                case .today: FamiliarTodayView(store: store, remote: remote)
                case .spaces: FamiliarSpacesView(store: store, remote: remote)
                case .chat: FamiliarChatView(store: store, remote: remote)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    // MARK: - Unpaired Onboarding

    private var onboardingView: some View {
        VStack(spacing: 20) {
            Spacer()
            Image(systemName: "sparkles")
                .font(.system(size: 52))
                .foregroundStyle(Color(red: 0.96, green: 0.76, blue: 0.42))
                .padding(24)
                .background(Color(red: 0.96, green: 0.76, blue: 0.42).opacity(0.14), in: Circle())

            VStack(spacing: 8) {
                Text("Meet Familiar")
                    .font(.system(size: 30, weight: .bold, design: .rounded))
                    .foregroundStyle(.white)
                Text("Your proactive personal agent backed by your Cantrip Mac. Get timely suggestions and launch custom interactive Spaces—without waiting for app updates.")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .frame(maxWidth: 330)
            }

            Button {
                store.showingSettings = true
            } label: {
                Label("Pair with Cantrip Mac", systemImage: "link.badge.plus")
                    .font(.headline)
                    .foregroundStyle(.black)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .background(Color(red: 0.96, green: 0.76, blue: 0.42), in: Capsule())
            }
            .accessibilityIdentifier("onboarding.pair")

            Text("Or scan a pairing link printed by `cantrip pair` on your Mac.")
                .font(.caption)
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color(red: 0.05, green: 0.055, blue: 0.08).ignoresSafeArea())
    }
}
