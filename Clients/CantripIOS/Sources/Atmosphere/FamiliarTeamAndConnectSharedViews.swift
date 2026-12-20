import SwiftUI

// MARK: - Shared Mascot Team Group Chat, Live Space Tiles, and Plug-and-Play Connect Views
// Compiled into BOTH CantripFamiliar (iOS / iPhone Duo) and CantripGatewayMac (macOS).

// MARK: - 1. Top Presence Strip (Speaking vs Quiet Mascots — Zero Tokens for Quiet)

struct FamiliarMascotPresenceStrip: View {
    let room: FamiliarTeamRoomModel
    let agents: [CantripSpecialistAgent]
    let onSelectMascot: (CantripSpecialistAgent) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var personalAgents: [CantripSpecialistAgent] {
        agents.filter { !$0.canAccessCodingProjects || room.memberAgentIDs.contains($0.id) }
    }

    private var speakingAgents: [CantripSpecialistAgent] {
        let speakingSet = Set(room.speakingAgentIDs)
        let mutedSet = Set(room.mutedAgentIDs)
        return personalAgents.filter { speakingSet.contains($0.id) && !mutedSet.contains($0.id) }
    }

    private var quietAgents: [CantripSpecialistAgent] {
        let speakingSet = Set(speakingAgents.map(\.id))
        return personalAgents.filter { !speakingSet.contains($0.id) }
    }

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 14) {
                ForEach(speakingAgents) { agent in
                    let isStreaming = agent.isStreaming == true
                    Button { onSelectMascot(agent) } label: {
                        VStack(spacing: 5) {
                            FamiliarMascotAvatar(
                                mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id,
                                accentHex: agent.accent,
                                size: 46,
                                presence: isStreaming ? .speaking : .active
                            )
                            Text(shortLabel(agent.name))
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                .lineLimit(1)
                            Text(isStreaming ? "Speaking" : "Active")
                                .font(.system(size: 9.5, weight: .medium))
                                .foregroundStyle(isStreaming ? FamiliarAtmosphereTheme.violet(colorScheme) : FamiliarAtmosphereTheme.emerald(colorScheme))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("familiar.team.mascot.speaking.\(agent.id)")
                }

                if !speakingAgents.isEmpty && !quietAgents.isEmpty {
                    Rectangle()
                        .fill(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                        .frame(width: 1, height: 42)
                }

                ForEach(quietAgents) { agent in
                    Button { onSelectMascot(agent) } label: {
                        VStack(spacing: 5) {
                            FamiliarMascotAvatar(
                                mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name, isCoding: agent.canAccessCodingProjects).id,
                                accentHex: agent.accent,
                                size: 36,
                                presence: .quiet
                            )
                            Text(shortLabel(agent.name))
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                                .lineLimit(1)
                            Text("Quiet")
                                .font(.system(size: 9))
                                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme).opacity(0.8))
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("familiar.team.mascot.quiet.\(agent.id)")
                }

                Spacer(minLength: 8)
                Text("Tap to invite")
                    .font(.caption2)
                    .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                    .lineLimit(1)
                    .padding(.trailing, 4)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 10)
        }
        .familiarGlassCard(cornerRadius: 20, elevated: false)
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("familiar.team.presenceStrip")
    }

    private func shortLabel(_ name: String) -> String {
        name.split(separator: " ").first.map(String.init) ?? name
    }
}

// MARK: - 2. Mascot Team Group Chat View (Group Rooms + 1:1 DMs + Shared Context Chips)

struct FamiliarTeamChatView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Binding var selectedRoomID: String?
    let onInspectSharedContext: (FamiliarSharedContextModel) -> Void
    let onOpenDirectAgentChat: (String) -> Void
    var onEditMascot: ((CantripSpecialistAgent) -> Void)? = nil
    /// Set from outside (Familiar's island lots) to open the new-room sheet once.
    var newRoomRequest: Binding<Bool>? = nil
    @Environment(\.colorScheme) private var colorScheme

    @State private var draft = ""
    @State private var isSending = false
    @State private var showingRoomPicker = false
    @State private var showingNewRoomSheet = false
    @State private var selectedMascotForAction: CantripSpecialistAgent?
    @State private var showingMentionPicker = false

    private var activeRoom: FamiliarTeamRoomModel? {
        if let id = selectedRoomID, let found = remote.familiarTeamRooms.first(where: { $0.id == id }) {
            return found
        }
        return remote.familiarTeamRooms.first
    }

    var body: some View {
        VStack(spacing: 0) {
            if let room = activeRoom {
                roomHeader(room)
                    .padding(.horizontal, 14)
                    .padding(.top, 8)
                    .padding(.bottom, 6)

                FamiliarMascotPresenceStrip(room: room, agents: remote.agents) { agent in
                    selectedMascotForAction = agent
                }
                .padding(.horizontal, 14)
                .padding(.bottom, 8)

                messagesList(room)

                composerBar(room)
            } else {
                emptyRoomsState
            }
        }
        .task {
            await remote.refreshFamiliarTeam()
            if selectedRoomID == nil { selectedRoomID = remote.familiarTeamRooms.first?.id }
        }
        .sheet(isPresented: $showingRoomPicker) {
            FamiliarRoomSwitcherSheet(
                rooms: remote.familiarTeamRooms,
                agents: remote.agents,
                selectedRoomID: $selectedRoomID,
                onCreateRoom: {
                    showingRoomPicker = false
                    showingNewRoomSheet = true
                },
                onOpenDM: { agent in
                    showingRoomPicker = false
                    Task {
                        if let existing = remote.familiarTeamRooms.first(where: {
                            $0.isDirectMessage && $0.memberAgentIDs == [agent.id]
                        }) {
                            selectedRoomID = existing.id
                        } else if let created = await remote.createFamiliarTeamRoom(
                            name: agent.name,
                            subtitle: "Direct 1:1 companion chat",
                            memberAgentIDs: [agent.id],
                            isDirectMessage: true
                        ) {
                            selectedRoomID = created.id
                        }
                    }
                }
            )
            .presentationDetents([.medium, .large])
        }
        .onChange(of: newRoomRequest?.wrappedValue ?? false, initial: true) { _, requested in
            guard requested else { return }
            newRoomRequest?.wrappedValue = false
            showingNewRoomSheet = true
        }
        .sheet(isPresented: $showingNewRoomSheet) {
            FamiliarCreateTeamRoomSheet(remote: remote) { created in
                selectedRoomID = created.id
            }
        }
        .sheet(item: $selectedMascotForAction) { agent in
            if let room = activeRoom {
                FamiliarMascotPresenceSheet(
                    room: room,
                    agent: agent,
                    onToggleSpeaking: { speaking, muted in
                        Task {
                            await remote.toggleFamiliarTeamMascot(
                                roomID: room.id, agentID: agent.id, speaking: speaking, muted: muted
                            )
                        }
                    },
                    onOpenDM: {
                        selectedMascotForAction = nil
                        onOpenDirectAgentChat(agent.id)
                    },
                    onCustomizeMascot: onEditMascot.map { cb in
                        {
                            selectedMascotForAction = nil
                            cb(agent)
                        }
                    }
                )
                .presentationDetents([.height(310)])
            }
        }
    }

    private func roomHeader(_ room: FamiliarTeamRoomModel) -> some View {
        let speakingCount = Set(room.speakingAgentIDs).subtracting(room.mutedAgentIDs).count
        let quietCount = max(0, remote.agents.filter { !$0.canAccessCodingProjects }.count - speakingCount)
        return HStack(spacing: 10) {
            VStack(alignment: .leading, spacing: 2) {
                Text(room.name)
                    .font(.system(size: 16.5, weight: .bold, design: .rounded))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    .lineLimit(1)
                    .minimumScaleFactor(0.84)
                HStack(spacing: 6) {
                    Circle()
                        .fill(FamiliarAtmosphereTheme.emerald(colorScheme))
                        .frame(width: 6, height: 6)
                    Text("\(speakingCount) active in thread · \(quietCount) listening")
                        .font(.caption)
                        .foregroundStyle(FamiliarAtmosphereTheme.emerald(colorScheme))
                }
            }
            Spacer()
            Button {
                showingRoomPicker = true
            } label: {
                HStack(spacing: 5) {
                    Text("Rooms")
                        .font(.caption.weight(.semibold))
                    Image(systemName: "chevron.down")
                        .font(.system(size: 10, weight: .bold))
                }
                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .familiarGlassCard(cornerRadius: 14, elevated: true)
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("familiar.team.roomsButton")
        }
    }

    private func messagesList(_ room: FamiliarTeamRoomModel) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 12) {
                    if room.messages.isEmpty {
                        VStack(spacing: 8) {
                            Text("Mascot Team Room Ready")
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                            Text("Ask a question to hear concise 1–2 line takes from active mascots. Quiet mascots stay dimmed and use zero tokens until invited.")
                                .font(.caption)
                                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                .multilineTextAlignment(.center)
                                .frame(maxWidth: 320)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 36)
                    } else {
                        ForEach(room.messages) { msg in
                            FamiliarTeamMessageBubble(
                                message: msg,
                                onInspectSharedContext: onInspectSharedContext,
                                onAction: { action in
                                    Task {
                                        if action.kind == "keep_discussing" {
                                            await remote.continueFamiliarTeamDiscussion(roomID: room.id)
                                        } else {
                                            await remote.resolveFamiliarTeamAction(
                                                roomID: room.id, messageID: msg.id, actionID: action.id
                                            )
                                        }
                                    }
                                }
                            )
                            .id(msg.id)
                        }
                    }
                }
                .padding(.horizontal, 14)
                .padding(.vertical, 8)
            }
            .onChange(of: room.messages.count) { _, _ in
                if let last = room.messages.last {
                    withAnimation(.easeOut(duration: 0.2)) {
                        proxy.scrollTo(last.id, anchor: .bottom)
                    }
                }
            }
        }
    }

    private func composerBar(_ room: FamiliarTeamRoomModel) -> some View {
        VStack(spacing: 6) {
            if showingMentionPicker {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 8) {
                        ForEach(remote.agents.filter { !$0.canAccessCodingProjects }) { agent in
                            Button {
                                draft += (draft.isEmpty || draft.hasSuffix(" ") ? "" : " ") + "@\(agent.name) "
                                showingMentionPicker = false
                            } label: {
                                HStack(spacing: 6) {
                                    FamiliarMascotAvatar(
                                        mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id,
                                        accentHex: agent.accent,
                                        size: 20
                                    )
                                    Text("@\(agent.name)")
                                        .font(.caption.weight(.medium))
                                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 5)
                                .familiarGlassCard(cornerRadius: 12, elevated: true)
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.horizontal, 14)
                }
            }

            HStack(spacing: 8) {
                Button {
                    showingMentionPicker.toggle()
                } label: {
                    Text("@")
                        .font(.system(size: 14, weight: .bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                        .frame(width: 34, height: 34)
                        .background(FamiliarAtmosphereTheme.subtleDivider(colorScheme), in: Circle())
                        .frame(width: 44, height: 44)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Mention a mascot")

                TextField("Jump in or @pull in a mascot…", text: $draft, axis: .vertical)
                    .lineLimit(1...4)
                    .textFieldStyle(.plain)
                    .font(.system(size: 14.5))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    .onSubmit { send(room: room) }
                    .accessibilityIdentifier("familiar.team.composer")

                Button {
                    send(room: room)
                } label: {
                    let empty = draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    Group {
                        if isSending {
                            ProgressView().controlSize(.small)
                        } else {
                            Image(systemName: "arrow.up")
                                .font(.system(size: 14, weight: .bold))
                                .foregroundStyle(empty ? FamiliarAtmosphereTheme.mutedText(colorScheme) : .white)
                        }
                    }
                    .frame(width: 34, height: 34)
                    .background(
                        empty
                            ? AnyShapeStyle(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                            : AnyShapeStyle(FamiliarAtmosphereTheme.userBubbleGradient),
                        in: Circle()
                    )
                    .frame(width: 44, height: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(isSending || draft.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .accessibilityIdentifier("familiar.team.send")
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .familiarGlassCard(cornerRadius: 24, elevated: true)
            .padding(.horizontal, 14)
            .padding(.bottom, 8)
        }
    }

    private func send(room: FamiliarTeamRoomModel) {
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty, !isSending else { return }
        draft = ""
        isSending = true
        Task {
            _ = await remote.sendFamiliarTeamMessage(roomID: room.id, text: text)
            isSending = false
        }
    }

    private var emptyRoomsState: some View {
        VStack(spacing: 14) {
            FamiliarMascotAvatar(mascotID: "fox", size: 64, presence: .speaking)
            Text("Start a Mascot Team Room")
                .font(.headline)
                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
            Text("Bring your specialist mascots together for fast, concise decisions with shared context chips and zero tokens for quiet companions.")
                .font(.subheadline)
                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 300)
            Button {
                showingNewRoomSheet = true
            } label: {
                Label("Create Team Room", systemImage: "plus")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 18)
                    .padding(.vertical, 10)
                    .background(FamiliarAtmosphereTheme.userBubbleGradient, in: Capsule())
            }
            .buttonStyle(.plain)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

struct FamiliarTeamMessageBubble: View {
    let message: FamiliarTeamMessageModel
    let onInspectSharedContext: (FamiliarSharedContextModel) -> Void
    let onAction: (FamiliarTeamActionModel) -> Void
    @Environment(\.colorScheme) private var colorScheme

    private var isUser: Bool { message.senderKind == "user" }
    private var isConsensus: Bool { message.senderKind == "familiarConsensus" }
    private var senderColor: Color { FamiliarAtmosphereTheme.hexColor(message.senderAccent) }

    var body: some View {
        if isUser {
            VStack(alignment: .trailing, spacing: 4) {
                Text(message.text)
                    .font(.system(size: 14.5))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 10)
                    .background(FamiliarAtmosphereTheme.userBubbleGradient, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                    .frame(maxWidth: 520, alignment: .trailing)

                if !message.shortTimeLabel.isEmpty {
                    Text(message.shortTimeLabel)
                        .font(.caption2)
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                        .padding(.trailing, 4)
                }
            }
            .frame(maxWidth: .infinity, alignment: .trailing)
        } else {
            HStack(alignment: .bottom, spacing: 10) {
                FamiliarMascotAvatar(
                    mascotID: message.senderMascotID,
                    accentHex: message.senderAccent,
                    size: 32,
                    presence: isConsensus ? .speaking : .neutral
                )

                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        Text(message.senderName)
                            .font(.caption.weight(.bold))
                            .foregroundStyle(isConsensus ? FamiliarAtmosphereTheme.violet(colorScheme) : senderColor)
                        if !message.shortTimeLabel.isEmpty {
                            Text(message.shortTimeLabel)
                                .font(.caption2)
                                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                        }
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        if let replyAuthor = message.replyToAuthor, let excerpt = message.replyToExcerpt {
                            HStack(spacing: 5) {
                                Image(systemName: "arrow.turn.down.right")
                                    .font(.system(size: 10, weight: .semibold))
                                Text("@\(replyAuthor): \(excerpt)")
                                    .lineLimit(1)
                            }
                            .font(.caption2)
                            .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                            .padding(.horizontal, 9)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity, alignment: .leading)
                            .background(Color.white.opacity(colorScheme == .dark ? 0.05 : 0.04), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(alignment: .leading) {
                                RoundedRectangle(cornerRadius: 2).fill(senderColor).frame(width: 2.5)
                            }
                        }

                        Text(message.text)
                            .font(.system(size: 14.5))
                            .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                            .fixedSize(horizontal: false, vertical: true)

                        if let shared = message.sharedContext {
                            Button {
                                onInspectSharedContext(shared)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: "paperclip")
                                        .font(.system(size: 11, weight: .semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                                    Text(shared.chipLabel)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                        .lineLimit(1)
                                    Image(systemName: "chevron.right")
                                        .font(.system(size: 10, weight: .bold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                                }
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(FamiliarAtmosphereTheme.violet(colorScheme).opacity(0.14), in: Capsule())
                                .overlay(Capsule().strokeBorder(FamiliarAtmosphereTheme.violet(colorScheme).opacity(0.32), lineWidth: 0.9))
                            }
                            .buttonStyle(.plain)
                            .accessibilityIdentifier("familiar.team.sharedContextChip")
                        }

                        if !message.actions.isEmpty {
                            HStack(spacing: 8) {
                                ForEach(message.actions) { action in
                                    let resolved = action.resolvedState != nil
                                    Button {
                                        onAction(action)
                                    } label: {
                                        Text(resolved ? "\(action.label) ✓" : action.label)
                                            .font(.caption.weight(.semibold))
                                            .foregroundStyle(action.style == "primary" && !resolved ? .white : FamiliarAtmosphereTheme.primaryText(colorScheme))
                                            .padding(.horizontal, 12)
                                            .padding(.vertical, 6)
                                            .background(
                                                action.style == "primary" && !resolved
                                                    ? AnyShapeStyle(FamiliarAtmosphereTheme.userBubbleGradient)
                                                    : AnyShapeStyle(Color.white.opacity(colorScheme == .dark ? 0.10 : 0.08)),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)
                                    .disabled(resolved)
                                }
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.vertical, 10)
                    .familiarGlassCard(cornerRadius: 16, elevated: isConsensus)
                    .overlay(alignment: .leading) {
                        RoundedRectangle(cornerRadius: 2)
                            .fill(isConsensus ? FamiliarAtmosphereTheme.violet(colorScheme) : senderColor)
                            .frame(width: 2.5)
                            .padding(.vertical, 8)
                    }
                }
                Spacer(minLength: 16)
            }
        }
    }
}

// MARK: - 3. Shared Context Inspector (Sheet on Folded / 40% Right Pane on Duo & Mac)

struct FamiliarSharedContextInspectorView: View {
    let context: FamiliarSharedContextModel
    var onClose: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 14) {
                HStack {
                    Label(context.title, systemImage: "paperclip")
                        .font(.system(size: 16, weight: .bold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    Spacer()
                    if let onClose {
                        Button(action: onClose) {
                            Image(systemName: "xmark")
                                .font(.caption.weight(.bold))
                                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                .frame(width: 28, height: 28)
                                .background(Color.white.opacity(0.08), in: Circle())
                        }
                        .buttonStyle(.plain)
                    }
                }

                Text("Shared by \(context.fromAgentName)" + (context.recipientNames.isEmpty ? "" : " -> \(context.recipientNames.joined(separator: ", "))"))
                    .font(.caption)
                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))

                if !context.sources.isEmpty {
                    HStack(spacing: 6) {
                        ForEach(context.sources, id: \.self) { src in
                            Text(src)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(FamiliarAtmosphereTheme.emerald(colorScheme))
                                .padding(.horizontal, 8)
                                .padding(.vertical, 3)
                                .background(FamiliarAtmosphereTheme.emerald(colorScheme).opacity(0.14), in: Capsule())
                        }
                    }
                }

                if !context.metrics.isEmpty {
                    VStack(spacing: 8) {
                        ForEach(context.metrics) { metric in
                            HStack {
                                Text(metric.key)
                                    .font(.subheadline)
                                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                Spacer()
                                Text(metric.value)
                                    .font(.subheadline.weight(.bold))
                                    .foregroundStyle(metric.tone != nil ? FamiliarAtmosphereTheme.toneColor(metric.tone, for: colorScheme) : FamiliarAtmosphereTheme.primaryText(colorScheme))
                            }
                            if metric.id != context.metrics.last?.id {
                                Divider().overlay(FamiliarAtmosphereTheme.subtleDivider(colorScheme))
                            }
                        }
                    }
                    .padding(14)
                    .familiarGlassCard(cornerRadius: 16, elevated: true)
                }

                if let notes = context.notes, !notes.isEmpty {
                    Text(notes)
                        .font(.subheadline)
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        .padding(14)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .familiarGlassCard(cornerRadius: 16, elevated: false)
                }
            }
            .padding(16)
        }
        .accessibilityIdentifier("familiar.sharedContext.inspector")
    }
}

// MARK: - 4. Live Widget Space Tile (Real Space Data — Zero Fake Metrics)

struct FamiliarLiveSpaceTile: View {
    let space: CantripSpaceSummary
    var isPinnedToPane: Bool = false
    let onOpen: () -> Void
    var onOpenBeside: (() -> Void)? = nil
    var onTogglePin: (() -> Void)? = nil
    @Environment(\.colorScheme) private var colorScheme

    private var accent: Color { FamiliarAtmosphereTheme.hexColor(space.accent) }

    var body: some View {
        Button(action: onOpen) {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Image(systemName: space.symbol)
                        .font(.system(size: 15, weight: .semibold))
                        .foregroundStyle(accent)
                        .frame(width: 30, height: 30)
                        .background(accent.opacity(0.18), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                    Spacer()
                    if let badge = space.liveBadge, !badge.isEmpty {
                        Text(badge)
                            .font(.system(size: 9.5, weight: .bold))
                            .foregroundStyle(FamiliarAtmosphereTheme.emerald(colorScheme))
                            .padding(.horizontal, 7)
                            .padding(.vertical, 3)
                            .background(FamiliarAtmosphereTheme.emerald(colorScheme).opacity(0.15), in: Capsule())
                    } else if space.pinned {
                        Image(systemName: "pin.fill")
                            .font(.system(size: 10))
                            .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                    }
                }

                Text(space.name)
                    .font(.system(size: 15, weight: .semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                    .lineLimit(1)

                if let metric = space.liveMetricValue, !metric.isEmpty {
                    HStack(alignment: .firstTextBaseline, spacing: 5) {
                        Text(metric)
                            .font(.system(size: 20, weight: .bold, design: .rounded))
                            .foregroundStyle(accent)
                            .lineLimit(1)
                        if let label = space.liveMetricLabel, !label.isEmpty {
                            Text(label)
                                .font(.caption)
                                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                .lineLimit(1)
                        }
                    }
                } else if let subtitle = space.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption)
                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                        .lineLimit(2)
                } else {
                    Text(space.sources.isEmpty ? "Interactive Space" : "\(space.sources.count) live source\(space.sources.count == 1 ? "" : "s")")
                        .font(.caption)
                        .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                }
            }
            .padding(14)
            .frame(maxWidth: .infinity, minHeight: 112, alignment: .topLeading)
            .familiarGlassCard(cornerRadius: 18, elevated: isPinnedToPane)
            .overlay(
                RoundedRectangle(cornerRadius: 18, style: .continuous)
                    .strokeBorder(isPinnedToPane ? FamiliarAtmosphereTheme.violet(colorScheme).opacity(0.75) : .clear, lineWidth: 1.5)
            )
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onOpen) { Label("Open Space", systemImage: "arrow.up.left.and.arrow.down.right") }
            if let onOpenBeside {
                Button(action: onOpenBeside) { Label("Open Beside Chat", systemImage: "rectangle.split.2x1") }
            }
            if let onTogglePin {
                Button(action: onTogglePin) { Label(space.pinned ? "Unpin" : "Pin", systemImage: space.pinned ? "pin.slash" : "pin") }
            }
        }
        .accessibilityIdentifier("familiar.space.tile.\(space.id)")
    }
}

// MARK: - 5. Plug-and-Play Connect Hub View

struct FamiliarConnectHubView: View {
    @ObservedObject var remote: CantripRemoteModel
    @Environment(\.colorScheme) private var colorScheme

    @State private var showingAddWizard = false
    @State private var presetForWizard: FamiliarConnectCatalogItemModel?
    @State private var serverForPermissions: FamiliarConnectServerModel?

    private var snapshot: FamiliarConnectSnapshotModel? { remote.familiarConnect }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                headerRow
                connectedSection
                catalogSection
                if let codingHub = snapshot?.codingHub {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("ON-DEMAND BRIDGE")
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                        FamiliarCodingHubCard(status: codingHub)
                    }
                }
            }
            .padding(.horizontal, 16)
            .padding(.top, 10)
            .padding(.bottom, 96)
        }
        .task { await remote.refreshFamiliarConnect() }
        .refreshable { await remote.refreshFamiliarConnect() }
        .sheet(isPresented: $showingAddWizard) {
            FamiliarAddConnectionWizardSheet(remote: remote, preset: presetForWizard)
        }
        .sheet(item: $serverForPermissions) { server in
            FamiliarConnectPermissionsSheet(remote: remote, server: server)
                .presentationDetents([.medium, .large])
        }
    }

    private var headerRow: some View {
        HStack {
            VStack(alignment: .leading, spacing: 2) {
                Text("Connect")
                    .font(.system(size: 26, weight: .bold, design: .rounded))
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                Text("Plug-and-play tools with zero-exposure Keychain secrets")
                    .font(.caption)
                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
            }
            Spacer()
            Button {
                presetForWizard = nil
                showingAddWizard = true
            } label: {
                Label("Add", systemImage: "plus")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 14)
                    .padding(.vertical, 8)
                    .background(FamiliarAtmosphereTheme.userBubbleGradient, in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("familiar.connect.add")
        }
    }

    private var connectedSection: some View {
        let servers = snapshot?.servers ?? []
        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("CONNECTED CAPABILITIES")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                Spacer()
                Text("\(servers.filter(\.enabled).count) active")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(FamiliarAtmosphereTheme.emerald(colorScheme))
            }

            if servers.isEmpty {
                Text("No external connections configured yet. Tap a preset below or Add Connection to connect an MCP server, API key, or webhook.")
                    .font(.subheadline)
                    .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                    .padding(14)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .familiarGlassCard(cornerRadius: 16, elevated: false)
            } else {
                VStack(spacing: 8) {
                    ForEach(servers) { server in
                        Button {
                            serverForPermissions = server
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: server.remote ? "globe" : "cpu")
                                    .font(.system(size: 15, weight: .semibold))
                                    .foregroundStyle(FamiliarAtmosphereTheme.toneColor(server.health))
                                    .frame(width: 34, height: 34)
                                    .background(FamiliarAtmosphereTheme.toneColor(server.health).opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                                VStack(alignment: .leading, spacing: 2) {
                                    Text(server.displayName)
                                        .font(.subheadline.weight(.semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                    Text(permissionSummary(for: server))
                                        .font(.caption)
                                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                        .lineLimit(1)
                                }
                                Spacer()
                                HStack(spacing: 5) {
                                    Circle()
                                        .fill(FamiliarAtmosphereTheme.toneColor(server.health))
                                        .frame(width: 7, height: 7)
                                    Text(server.healthDetail)
                                        .font(.caption2.weight(.semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.toneColor(server.health, for: colorScheme))
                                }
                                .padding(.horizontal, 9)
                                .padding(.vertical, 4)
                                    .background(FamiliarAtmosphereTheme.toneColor(server.health, for: colorScheme).opacity(0.14), in: Capsule())
                            }
                            .padding(12)
                            .familiarGlassCard(cornerRadius: 16, elevated: false)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("familiar.connect.server.\(server.name)")
                    }
                }
            }
        }
    }

    private var catalogSection: some View {
        let items = snapshot?.catalog ?? []
        return VStack(alignment: .leading, spacing: 10) {
            Text("CAPABILITY CATALOG")
                .font(.caption2.weight(.bold))
                .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))

            LazyVGrid(columns: [GridItem(.adaptive(minimum: 155, maximum: 240), spacing: 10)], spacing: 10) {
                ForEach(items) { item in
                    Button {
                        presetForWizard = item
                        showingAddWizard = true
                    } label: {
                        VStack(alignment: .leading, spacing: 7) {
                            HStack {
                                Image(systemName: item.symbol)
                                    .font(.system(size: 14, weight: .semibold))
                                    .foregroundStyle(FamiliarAtmosphereTheme.hexColor(item.accent))
                                    .frame(width: 28, height: 28)
                                    .background(FamiliarAtmosphereTheme.hexColor(item.accent).opacity(0.16), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                                Spacer()
                                Text(item.category)
                                    .font(.system(size: 10, weight: .semibold))
                                    .foregroundStyle(FamiliarAtmosphereTheme.mutedText(colorScheme))
                            }
                            Text(item.name)
                                .font(.subheadline.weight(.semibold))
                                .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                .lineLimit(1)
                            Text(item.subtitle)
                                .font(.caption2)
                                .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                .lineLimit(2)
                        }
                        .padding(12)
                        .frame(maxWidth: .infinity, alignment: .topLeading)
                        .familiarGlassCard(cornerRadius: 16, elevated: false)
                    }
                    .buttonStyle(.plain)
                }
            }
        }
    }

    private func permissionSummary(for server: FamiliarConnectServerModel) -> String {
        let roCount = server.agentPermissions.values.filter { $0 == "readOnly" }.count
        let askCount = server.agentPermissions.values.filter { $0 == "askBeforeActing" }.count
        if roCount == 0 && askCount == 0 {
            return server.credentialsConfigured ? "Keychain secret stored · Tap for mascot permissions" : "Tap to configure mascot permissions"
        }
        var parts: [String] = []
        if roCount > 0 { parts.append("\(roCount) Read-only") }
        if askCount > 0 { parts.append("\(askCount) Ask first") }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Supporting Sheets (Room Switcher, New Room, Mascot Presence, Add Connection Wizard, Permissions)

private struct FamiliarRoomSwitcherSheet: View {
    let rooms: [FamiliarTeamRoomModel]
    let agents: [CantripSpecialistAgent]
    @Binding var selectedRoomID: String?
    let onCreateRoom: () -> Void
    let onOpenDM: (CantripSpecialistAgent) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            List {
                Section("Group Rooms") {
                    ForEach(rooms.filter { !$0.isDirectMessage }) { room in
                        Button {
                            selectedRoomID = room.id
                            dismiss()
                        } label: {
                            HStack {
                                Text(room.name).foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                Spacer()
                                if selectedRoomID == room.id {
                                    Image(systemName: "checkmark").foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                                }
                            }
                        }
                    }
                    Button(action: onCreateRoom) {
                        Label("New Team Room", systemImage: "plus.circle.fill")
                            .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                    }
                }

                Section("1:1 Mascot DMs") {
                    ForEach(agents.filter { !$0.canAccessCodingProjects }) { agent in
                        Button {
                            onOpenDM(agent)
                        } label: {
                            HStack(spacing: 10) {
                                FamiliarMascotAvatar(
                                    mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id,
                                    accentHex: agent.accent,
                                    size: 28
                                )
                                VStack(alignment: .leading) {
                                    Text(agent.name).foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                    Text(agent.subtitle).font(.caption).foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))
                                }
                            }
                        }
                    }
                }
            }
            .navigationTitle("Team Rooms & DMs")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}

private struct FamiliarCreateTeamRoomSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    let onCreated: (FamiliarTeamRoomModel) -> Void
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var subtitle = ""
    @State private var selectedAgentIDs: Set<String> = []
    @State private var isCreating = false
    @State private var creationError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Room Details") {
                    TextField("Room name (e.g. Weekend Trip Planning)", text: $name)
                    TextField("Goal or topic (optional)", text: $subtitle)
                    if let creationError { Text(creationError).foregroundStyle(.red) }
                }
                Section("Active Mascots") {
                    ForEach(remote.agents.filter { !$0.canAccessCodingProjects }) { agent in
                        Toggle(isOn: Binding(
                            get: { selectedAgentIDs.contains(agent.id) },
                            set: { on in
                                if on { selectedAgentIDs.insert(agent.id) } else { selectedAgentIDs.remove(agent.id) }
                            }
                        )) {
                            HStack(spacing: 10) {
                                FamiliarMascotAvatar(
                                    mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id,
                                    accentHex: agent.accent,
                                    size: 26
                                )
                                Text(agent.name)
                            }
                        }
                    }
                }
            }
            .navigationTitle("New Team Room")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Create") {
                        isCreating = true
                        creationError = nil
                        Task {
                            if let room = await remote.createFamiliarTeamRoom(
                                name: name.trimmingCharacters(in: .whitespacesAndNewlines),
                                subtitle: subtitle,
                                memberAgentIDs: Array(selectedAgentIDs)
                            ) {
                                onCreated(room)
                                dismiss()
                            } else {
                                creationError = remote.errorMessage ?? "The Mac did not confirm the new room."
                            }
                            isCreating = false
                        }
                    }
                    .disabled(isCreating || name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }
}

private struct FamiliarMascotPresenceSheet: View {
    let room: FamiliarTeamRoomModel
    let agent: CantripSpecialistAgent
    let onToggleSpeaking: (Bool, Bool) -> Void
    let onOpenDM: () -> Void
    var onCustomizeMascot: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    private var isSpeaking: Bool {
        room.speakingAgentIDs.contains(agent.id) && !room.mutedAgentIDs.contains(agent.id)
    }

    var body: some View {
        VStack(spacing: 16) {
            FamiliarMascotAvatar(
                mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id,
                accentHex: agent.accent,
                size: 56,
                presence: isSpeaking ? .speaking : .quiet
            )
            VStack(spacing: 3) {
                Text(agent.name)
                    .font(.headline)
                    .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                Text(isSpeaking ? "Active in this room" : "Quiet · 0 tokens consumed")
                    .font(.caption)
                    .foregroundStyle(isSpeaking ? FamiliarAtmosphereTheme.emerald(colorScheme) : FamiliarAtmosphereTheme.secondaryText(colorScheme))
            }

            HStack(spacing: 10) {
                Button {
                    onToggleSpeaking(!isSpeaking, isSpeaking)
                    dismiss()
                } label: {
                    Label(isSpeaking ? "Set Quiet (0 tokens)" : "Invite to Speak",
                          systemImage: isSpeaking ? "speaker.slash.fill" : "waveform")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.white)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 10)
                        .background(FamiliarAtmosphereTheme.userBubbleGradient, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                }
                .buttonStyle(.plain)

                Button(action: onOpenDM) {
                    Label("1:1 DM", systemImage: "bubble.left.fill")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                        .padding(.horizontal, 16)
                        .padding(.vertical, 10)
                        .familiarGlassCard(cornerRadius: 12, elevated: true)
                }
                .buttonStyle(.plain)
            }

            if let onCustomizeMascot {
                Button(action: onCustomizeMascot) {
                    Label("Customize Mascot & Rules", systemImage: "sparkles")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(FamiliarAtmosphereTheme.violet(colorScheme))
                }
                .buttonStyle(.plain)
            }
        }
        .padding(20)
    }
}

private struct FamiliarAddConnectionWizardSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    let preset: FamiliarConnectCatalogItemModel?
    @Environment(\.dismiss) private var dismiss

    @State private var name = ""
    @State private var kind = "mcp_remote"
    @State private var endpointURL = ""
    @State private var authMode = "bearer"
    @State private var headerName = "Authorization"
    @State private var secretValue = ""
    @State private var permissionMode: FamiliarConnectMode = .askBeforeActing
    @State private var isSubmitting = false
    @State private var localError: String?

    var body: some View {
        NavigationStack {
            Form {
                Section("Connection") {
                    TextField("Name (lowercase, e.g. finance-ledger)", text: $name)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        #endif
                    Picker("Type", selection: $kind) {
                        Text("Remote MCP Server").tag("mcp_remote")
                        Text("API Key Service").tag("api_key")
                        Text("Webhook").tag("webhook")
                    }
                    TextField("HTTPS Endpoint URL", text: $endpointURL)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .autocorrectionDisabled()
                        .keyboardType(.URL)
                        #endif
                }

                Section("Zero-Exposure Secret Brokering") {
                    Picker("Authentication", selection: $authMode) {
                        Text("Bearer Token").tag("bearer")
                        Text("Custom Header").tag("header")
                        Text("OAuth Sign-In").tag("oauth")
                        Text("None").tag("none")
                    }
                    if authMode == "header" {
                        TextField("Header Name (e.g. X-API-Key)", text: $headerName)
                    }
                    if authMode == "bearer" || authMode == "header" {
                        SecureField(preset?.secretFieldLabel ?? "API Key or Token (stored in Mac Keychain)", text: $secretValue)
                    }
                    Text("Secrets are sent directly into your Mac's Keychain and are never saved to JSON or shown again.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Section("Default Safety Mode") {
                    Picker("Default Mascot Permission", selection: $permissionMode) {
                        Text("Read-only").tag(FamiliarConnectMode.readOnly)
                        Text("Ask before acting").tag(FamiliarConnectMode.askBeforeActing)
                    }
                }

                if let err = localError ?? remote.errorMessage, !err.isEmpty {
                    Section {
                        Text(err).font(.caption).foregroundStyle(.orange)
                    }
                }
            }
            .navigationTitle(preset?.name ?? "Add Connection")
            .onAppear {
                if let preset {
                    name = preset.suggestedServerName
                    kind = preset.kind
                    headerName = preset.secretHeaderName ?? "Authorization"
                    authMode = preset.requiresSecret ? (headerName == "Authorization" ? "bearer" : "header") : "oauth"
                    permissionMode = FamiliarConnectMode(rawValue: preset.defaultPermission) ?? .askBeforeActing
                }
            }
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Connect") {
                        isSubmitting = true
                        localError = nil
                        Task {
                            let body = FamiliarConnectAddBody(
                                name: name,
                                kind: kind,
                                url: endpointURL,
                                authMode: authMode,
                                headerName: authMode == "header" ? headerName : nil,
                                secretValue: secretValue.isEmpty ? nil : secretValue,
                                defaultAgentIDs: nil,
                                permissionMode: permissionMode.rawValue
                            )
                            let ok = await remote.addFamiliarConnection(body)
                            secretValue = ""
                            isSubmitting = false
                            if ok { dismiss() } else { localError = remote.errorMessage }
                        }
                    }
                    .disabled(isSubmitting || name.isEmpty || endpointURL.isEmpty)
                }
            }
        }
    }
}

private struct FamiliarConnectPermissionsSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    let server: FamiliarConnectServerModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section("Per-Mascot Safety Permissions") {
                    ForEach(remote.agents.filter { !$0.canAccessCodingProjects }) { agent in
                        let currentRaw = server.agentPermissions[agent.id] ?? "off"
                        let current = FamiliarConnectMode(rawValue: currentRaw) ?? .off
                        HStack(spacing: 10) {
                            FamiliarMascotAvatar(
                                mascotID: agent.mascotID ?? FamiliarMascotSpec.resolve(mascotID: nil, agentName: agent.name).id,
                                accentHex: agent.accent,
                                size: 30
                            )
                            VStack(alignment: .leading, spacing: 1) {
                                Text(agent.name).font(.subheadline.weight(.medium))
                                Text(current.title).font(.caption2).foregroundStyle(.secondary)
                            }
                            Spacer()
                            Picker("", selection: Binding(
                                get: { current },
                                set: { next in
                                    Task {
                                        await remote.setFamiliarConnectPermission(
                                            agentID: agent.id, server: server.name, mode: next
                                        )
                                    }
                                }
                            )) {
                                ForEach(FamiliarConnectMode.allCases) { mode in
                                    Text(mode.title).tag(mode)
                                }
                            }
                            .pickerStyle(.segmented)
                            .frame(maxWidth: 210)
                        }
                    }
                }

                if server.source == "familiar-connect" {
                    Section {
                        Button("Remove Connection", role: .destructive) {
                            Task {
                                await remote.removeFamiliarConnection(name: server.name)
                                dismiss()
                            }
                        }
                    }
                }
            }
            .navigationTitle(server.displayName)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) { Button("Done") { dismiss() } }
            }
        }
    }
}
