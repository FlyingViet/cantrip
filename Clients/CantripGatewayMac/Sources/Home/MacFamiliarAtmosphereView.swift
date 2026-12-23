import SwiftUI

/// Dedicated macOS Familiar Atmosphere workspace inside Cantrip's Home window:
/// keeps Cantrip's dev/coding workspace completely separate while bringing the full Option B
/// Atmosphere experience (Home Concierge with 3-tier dynamic widgets & inline canvases, Mascot
/// Team Group Chat, Live Widget Spaces with 60/40 split, and Plug-and-Play Connect) to macOS.
struct MacFamiliarAtmosphereView: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var navigation: MacHomeNavigation
    @Environment(\.colorScheme) private var colorScheme

    @State private var draft = ""
    @State private var isSending = false
    @State private var toastMessage: String?
    @State private var mascotPickerAgent: CantripSpecialistAgent?
    @State private var mascotDraftID = "fox"
    @State private var mascotDraftAccent = "#A855F7"

    private var domain: FamiliarAmbientDomain {
        FamiliarAmbientDomain.resolve(tab: navigation.familiarTab)
    }

    private var messages: [CantripRemoteMessage] {
        remote.selectedSession?.transcript ?? []
    }

    var body: some View {
        ZStack(alignment: .bottom) {
            FamiliarAtmosphereBackdrop(domain: domain)

            VStack(spacing: 0) {
                topBar
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                workspaceBody
            }

            if let toast = toastMessage {
                Text(toast)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(.ultraThinMaterial, in: Capsule())
                    .padding(.bottom, 16)
            }
        }
        .task {
            await remote.selectFamiliar()
            await remote.refreshFamiliarTeam()
            await remote.refreshFamiliarConnect()
            if navigation.familiarTeamRoomID == nil {
                navigation.familiarTeamRoomID = remote.familiarTeamRooms.first?.id
            }
        }
        .sheet(item: $mascotPickerAgent) { agent in
            FamiliarMascotPickerSheet(
                agentName: agent.name,
                selectedMascotID: $mascotDraftID,
                selectedAccentHex: $mascotDraftAccent
            ) {
                Task {
                    _ = try? await remote.updateAgent(
                        id: agent.id,
                        patch: CantripAgentPatchBody(accent: mascotDraftAccent, mascotID: mascotDraftID)
                    )
                    showToast("Updated \(agent.name)'s mascot")
                }
            }
            .onAppear {
                mascotDraftID = agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id
                mascotDraftAccent = agent.accent
            }
        }
    }

    private var topBar: some View {
        HStack(spacing: 12) {
            HStack(spacing: 8) {
                FamiliarMascotAvatar(mascotID: "fox", accentHex: "#F59E6C", size: 30, presence: remote.selectedSession?.isStreaming == true ? .speaking : .neutral)
                VStack(alignment: .leading, spacing: 1) {
                    Text("Familiar")
                        .font(.system(size: 14, weight: .bold, design: .rounded))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    Text("Atmosphere · Personal & Business AI OS")
                        .font(.caption2)
                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                }
            }

            Spacer(minLength: 8)

            HStack(spacing: 3) {
                ForEach(FamiliarAtmosphereTab.allCases) { tab in
                    let selected = navigation.familiarTab == tab
                    Button {
                        withAnimation(.easeInOut(duration: 0.18)) {
                            navigation.familiarTab = tab
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: tab.symbol)
                                .font(.system(size: 11.5, weight: selected ? .bold : .medium))
                            Text(tab.title)
                                .font(.system(size: 12.5, weight: selected ? .bold : .medium))
                        }
                        .foregroundStyle(selected ? FamiliarAtmosphereTheme.pillActiveText(colorScheme) : FamiliarAtmosphereTheme.secondaryText(colorScheme))
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(Capsule().fill(selected ? FamiliarAtmosphereTheme.pillActiveFill(colorScheme) : .clear))
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("mac.familiar.tab.\(tab.rawValue)")
                }
            }
            .padding(3)
            .background(Capsule().fill(FamiliarAtmosphereTheme.glassDock(colorScheme)))
            .overlay(Capsule().strokeBorder(FamiliarAtmosphereTheme.glassBorder(colorScheme), lineWidth: 1))

            Spacer(minLength: 8)

            if let firstSpace = remote.homeSpaces.first(where: \.pinned) ?? remote.homeSpaces.first {
                let open = navigation.familiarRightPane != nil
                Button {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        if open {
                            navigation.familiarRightPane = nil
                        } else {
                            navigation.familiarRightPane = .space(id: firstSpace.id)
                        }
                    }
                } label: {
                    HStack(spacing: 5) {
                        Circle()
                            .fill(open ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.mutedText(colorScheme))
                            .frame(width: 6, height: 6)
                        Text(open ? "Pinned: \(firstSpace.name)" : "60/40 Split")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(open ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.secondaryText(colorScheme))
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .familiarGlassCard(cornerRadius: 14, elevated: open)
                }
                .buttonStyle(.plain)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 10)
    }

    @ViewBuilder
    private var workspaceBody: some View {
        if let rightPane = navigation.familiarRightPane {
            GeometryReader { geo in
                let gap: CGFloat = 12
                let usable = max(0, geo.size.width - gap - 24)
                let leftW = floor(usable * 0.60)
                let rightW = max(280, usable - leftW)
                HStack(spacing: gap) {
                    activeTabContent
                        .frame(width: leftW, height: geo.size.height - 16)
                        .familiarGlassCard(cornerRadius: 20, elevated: false)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))

                    rightPaneView(rightPane)
                        .frame(width: rightW, height: geo.size.height - 16)
                        .familiarGlassCard(cornerRadius: 20, elevated: false)
                        .clipShape(RoundedRectangle(cornerRadius: 20, style: .continuous))
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 8)
            }
        } else {
            activeTabContent
                .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
    }

    @ViewBuilder
    private var activeTabContent: some View {
        switch navigation.familiarTab {
        case .home:
            homeChatColumn
        case .team:
            FamiliarTeamChatView(
                remote: remote,
                selectedRoomID: $navigation.familiarTeamRoomID,
                onInspectSharedContext: { ctx in
                    navigation.familiarRightPane = .sharedContext(ctx)
                },
                onOpenDirectAgentChat: { agentID in
                    navigation.openAgent(agentID)
                },
                onEditMascot: { agent in
                    mascotPickerAgent = agent
                }
            )
        case .spaces:
            macSpacesView
        case .connect:
            FamiliarConnectHubView(remote: remote)
        }
    }

    private var homeChatColumn: some View {
        VStack(spacing: 0) {
            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 14) {
                        if messages.isEmpty {
                            VStack(spacing: 10) {
                                FamiliarMascotAvatar(mascotID: "fox", accentHex: "#F59E6C", size: 56, presence: .speaking)
                                Text("Ask Familiar anything")
                                    .font(.headline)
                                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                Text("Quick replies stay plain text; deliveries, flights, weather, menus, and custom interactive canvases appear automatically.")
                                    .font(.caption)
                                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                    .multilineTextAlignment(.center)
                                    .frame(maxWidth: 360)
                            }
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 48)
                        } else {
                            ForEach(messages) { msg in
                                macMessageRow(msg).id(msg.id)
                            }
                        }
                    }
                    .padding(16)
                }
                .onChange(of: messages.count) { _, _ in
                    if let last = messages.last {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }

            if let codingHub = remote.familiarConnect?.codingHub, codingHub.status == "running" {
                FamiliarCodingHubCard(status: codingHub) {
                    navigation.familiarTab = .connect
                }
                .padding(.horizontal, 16)
                .padding(.bottom, 6)
            }

            HStack(spacing: 10) {
                TextField("Ask Familiar anything…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    .onSubmit { sendHomeMessage() }
                Button {
                    sendHomeMessage()
                } label: {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 32, height: 32)
                        .background(
                            draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                                ? AnyShapeStyle(Color.white.opacity(0.14))
                                : AnyShapeStyle(FamiliarAtmosphereTheme.userBubbleGradient),
                            in: Circle()
                        )
                }
                .buttonStyle(.plain)
                .disabled(isSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 9)
            .familiarGlassCard(cornerRadius: 22, elevated: true)
            .padding(.horizontal, 16)
            .padding(.bottom, 12)
        }
    }

    @ViewBuilder
    private func macMessageRow(_ message: CantripRemoteMessage) -> some View {
        if message.role == "user" {
            HStack {
                Spacer(minLength: 60)
                Text(message.presentedText)
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(FamiliarAtmosphereTheme.userBubbleGradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
            }
        } else {
            let cards = CantripCard.forReply(
                cards: message.cards,
                weather: message.weatherCard,
                places: message.placeCard,
                links: message.linkPreviews
            )
            HStack(alignment: .top, spacing: 10) {
                FamiliarMascotAvatar(mascotID: "fox", accentHex: "#F59E6C", size: 30)
                VStack(alignment: .leading, spacing: 10) {
                    if !message.presentedText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Text(message.presentedText)
                            .font(.system(size: 14.5))
                            .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                            .padding(.horizontal, 13)
                            .padding(.vertical, 10)
                            .familiarGlassCard(cornerRadius: 16, elevated: false)
                    }
                    ForEach(cards) { card in
                        FamiliarTier2CardView(card: card, remote: remote) {
                            Task { await remote.refreshNow() }
                        }
                    }
                    if let canvases = message.inlineCanvases {
                        ForEach(canvases) { canvas in
                            FamiliarInlineCanvasBubble(
                                canvas: canvas,
                                canPinToPane: true,
                                onPinToPane: { c in navigation.familiarRightPane = .canvas(c) },
                                onSaveAsSpace: { c in
                                    do {
                                        let saved = try await remote.saveCanvasAsSpace(c)
                                        showToast("Saved “\(saved.space.name)” to Spaces")
                                    } catch {
                                        showToast(error.localizedDescription)
                                    }
                                }
                            )
                        }
                    }
                }
                Spacer(minLength: 24)
            }
        }
    }

    private var macSpacesView: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                Text("Live Widget Spaces")
                    .font(.system(size: 22, weight: .bold, design: .rounded))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 180, maximum: 260), spacing: 12)], spacing: 12) {
                    ForEach(remote.homeSpaces) { space in
                        FamiliarLiveSpaceTile(
                            space: space,
                            isPinnedToPane: navigation.familiarRightPane == .space(id: space.id),
                            onOpen: { navigation.familiarRightPane = .space(id: space.id) },
                            onOpenBeside: { navigation.familiarRightPane = .space(id: space.id) }
                        )
                    }
                }
            }
            .padding(16)
        }
    }

    @ViewBuilder
    private func rightPaneView(_ content: FamiliarRightPaneContent) -> some View {
        switch content {
        case .space(let id):
            let summary = remote.homeSpaces.first(where: { $0.id == id })
            VStack(spacing: 0) {
                HStack {
                    Text(summary?.name ?? "Live Space")
                        .font(.subheadline.weight(.bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    Spacer()
                    Button { navigation.familiarRightPane = nil } label: {
                        Image(systemName: "xmark")
                            .font(.caption.weight(.bold))
                    }
                    .buttonStyle(.plain)
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 10)
                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                CantripSpaceRunnerScreen(
                    remote: remote,
                    spaceID: id,
                    initialSummary: summary,
                    openChat: { prefill in
                        if let prefill { draft = prefill }
                        navigation.familiarTab = .home
                    },
                    sendToChat: { prompt in
                        draft = prompt
                        navigation.familiarTab = .home
                        sendHomeMessage()
                    },
                    embeddedInInspector: true
                )
            }
        case .canvas(let canvas):
            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    HStack {
                        Text(canvas.title)
                            .font(.subheadline.weight(.bold))
                            .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        Spacer()
                        Button { navigation.familiarRightPane = nil } label: {
                            Image(systemName: "xmark").font(.caption.weight(.bold))
                        }
                        .buttonStyle(.plain)
                    }
                    FamiliarInlineCanvasBubble(
                        canvas: canvas,
                        canPinToPane: false,
                        onSaveAsSpace: { c in
                            if let saved = try? await remote.saveCanvasAsSpace(c) {
                                showToast("Saved “\(saved.space.name)” to Spaces")
                            }
                        }
                    )
                }
                .padding(12)
            }
        case .sharedContext(let ctx):
            FamiliarSharedContextInspectorView(context: ctx) {
                navigation.familiarRightPane = nil
            }
        }
    }

    private func sendHomeMessage() {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        draft = ""
        isSending = true
        Task {
            defer { isSending = false }
            await remote.selectFamiliar()
            _ = await remote.sendWithOutbox(text, mode: .auto, sessionID: CantripFamiliarIdentity.sessionID)
        }
    }

    private func showToast(_ text: String) {
        toastMessage = text
        Task {
            try? await Task.sleep(for: .seconds(2.5)) // check:allow-timer: brief ephemeral UI toast dismissal
            if toastMessage == text { toastMessage = nil }
        }
    }
}
