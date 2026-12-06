import SwiftUI

// Full-Screen 3-State Watch Face Mode for CantripWatch:
// 1. Wrist Raised (Idle): full-bleed cosmic Pip clock, date + active-tabs pill, breathing Pip
//    mascot (tap anywhere on Pip for Familiar full-duplex), and bottom Digital-Crown-scrollable
//    dock for pinned Watch Surfaces, voice status, and quick Settings access.
// 2. Active Voice / Task Card: clock tucks neatly into the top-left corner while the face morphs
//    into live interactive Watch Surfaces (Approve/Deny, Weather, choices, toggles, steppers,
//    compact Pip + waveform/transcript) and glides back to the clock when dismissed/done.
// 3. Wrist Down Always-On Display (isLuminanceReduced): pure OLED black (#000000), ultra-thin
//    clock digits, minimal sleepy wireframe Pip, and subtle status line.

// MARK: - Pure State Machine & Dock Models (Unit-Tested)

enum WatchFaceDisplayState: Equatable {
    case idleClock
    case activeSurface
    case alwaysOn

    static func resolve(
        isLuminanceReduced: Bool,
        isDuplexLive: Bool,
        isDuplexConnecting: Bool,
        phase: WatchVoiceModel.Phase,
        hasPendingApproval: Bool,
        hasExpandedSurface: Bool,
        hasActiveSurfaces: Bool
    ) -> Self {
        if isLuminanceReduced { return .alwaysOn }
        if isDuplexLive || isDuplexConnecting { return .activeSurface }
        if phase != .ready { return .activeSurface }
        if hasPendingApproval { return .activeSurface }
        if hasExpandedSurface && hasActiveSurfaces { return .activeSurface }
        return .idleClock
    }
}

struct WatchFaceDockItem: Equatable, Identifiable {
    enum Action: Equatable {
        case openSurface(String)
        case openConversation
        case startVoice
        case openSettings
    }

    let id: String
    let eyebrow: String
    let title: String
    let accent: Color
    let action: Action

    static func build(
        surfaces: [WatchSurface],
        duplexReady: Bool,
        workingTabCount: Int,
        totalTabCount: Int,
        lastReply: String?,
        fallbackReason: String?,
        qaDockHint: String? = nil
    ) -> [WatchFaceDockItem] {
        var items: [WatchFaceDockItem] = []

        if let qaDockHint, !qaDockHint.isEmpty {
            items.append(
                WatchFaceDockItem(
                    id: "qa-dock",
                    eyebrow: "NEXT UP · CROWN FOR CARDS",
                    title: qaDockHint,
                    accent: .cantripAccent,
                    action: surfaces.first.map { .openSurface($0.id) } ?? .startVoice
                )
            )
        }

        for surface in surfaces.prefix(4) {
            let eyebrow: String
            switch surface.kind {
            case "approval": eyebrow = "NEEDS APPROVAL · TAP"
            case "question": eyebrow = "QUESTION · TAP"
            case "weather": eyebrow = "WEATHER · CROWN FOR CARDS"
            case "space": eyebrow = "SPACE · CROWN FOR CARDS"
            default: eyebrow = "PINNED · CROWN FOR CARDS"
            }
            let detail = surface.subtitle.map { "\($0)" }
            let label = detail.map { "\(surface.title) · \($0)" } ?? surface.title
            items.append(
                WatchFaceDockItem(
                    id: "surface-\(surface.id)",
                    eyebrow: eyebrow,
                    title: label,
                    accent: WatchSurfaceTone.color(for: surface.accent),
                    action: .openSurface(surface.id)
                )
            )
        }

        if let fallbackReason, !fallbackReason.isEmpty {
            items.append(
                WatchFaceDockItem(
                    id: "fallback",
                    eyebrow: "FALLBACK · TAP TO RETRY",
                    title: fallbackReason,
                    accent: .orange,
                    action: .startVoice
                )
            )
        }

        let voiceTitle: String
        if duplexReady {
            voiceTitle = workingTabCount > 0
                ? "Familiar Duplex · \(workingTabCount) working"
                : "Familiar Duplex · Ready"
        } else {
            voiceTitle = totalTabCount > 0
                ? "Familiar Voice · \(totalTabCount) tabs"
                : "Tap Pip · Familiar Voice"
        }
        items.append(
            WatchFaceDockItem(
                id: "voice-status",
                eyebrow: items.isEmpty ? "FAMILIAR · CROWN FOR CARDS" : "FAMILIAR VOICE",
                title: voiceTitle,
                accent: duplexReady ? Color(red: 0.28, green: 0.88, blue: 0.72) : .cantripAccent,
                action: .startVoice
            )
        )

        if let lastReply, !lastReply.isEmpty {
            items.append(
                WatchFaceDockItem(
                    id: "last-reply",
                    eyebrow: "LAST FROM FAMILIAR",
                    title: lastReply,
                    accent: .cantripAccent,
                    action: .openConversation
                )
            )
        }

        items.append(
            WatchFaceDockItem(
                id: "settings",
                eyebrow: "SETTINGS · RETURN TO CLOCK",
                title: "Face Mode & Familiar Voice",
                accent: .secondary,
                action: .openSettings
            )
        )
        return items
    }
}

enum WatchFaceFormatter {
    static func dateLabel(_ date: Date, dotSeparator: Bool = false) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = dotSeparator ? "EEE · MMM d" : "EEE MMM d"
        return formatter.string(from: date).uppercased()
    }

    static func clockComponents(_ date: Date) -> (hour: String, minute: String) {
        let calendar = Calendar.current
        let hour24 = calendar.component(.hour, from: date)
        let minute = calendar.component(.minute, from: date)
        let uses24 = DateFormatter.dateFormat(fromTemplate: "j", options: 0, locale: .current)?.contains("a") == false
        let displayHour = uses24 ? hour24 : ((hour24 % 12 == 0) ? 12 : hour24 % 12)
        return (String(displayHour), String(format: "%02d", minute))
    }

    static func statusPillText(workingTabCount: Int, totalTabCount: Int, duplexReady: Bool) -> String {
        if workingTabCount > 0 {
            return "\(workingTabCount) \(workingTabCount == 1 ? "TAB" : "TABS")"
        }
        if totalTabCount > 0 {
            return "\(totalTabCount) \(totalTabCount == 1 ? "TAB" : "TABS")"
        }
        return duplexReady ? "DUPLEX" : "READY"
    }

    static func alwaysOnStatusLine(
        hasPendingApproval: Bool,
        isDuplexLive: Bool,
        workingTabCount: Int,
        totalTabCount: Int,
        duplexReady: Bool
    ) -> String {
        if hasPendingApproval { return "Approval waiting" }
        if isDuplexLive { return "Familiar voice live" }
        let suffix = duplexReady ? "duplex ready" : "standby"
        if workingTabCount > 0 {
            return "\(workingTabCount) \(workingTabCount == 1 ? "tab" : "tabs") working · \(suffix)"
        }
        if totalTabCount > 0 {
            return "\(totalTabCount) \(totalTabCount == 1 ? "tab" : "tabs") · \(suffix)"
        }
        return duplexReady ? "Familiar duplex ready" : "Cantrip standing by"
    }
}

// MARK: - Root Full-Screen Watch Face Container

struct WatchFaceModeContainerView: View {
    @ObservedObject var model: WatchVoiceModel
    @Environment(\.isLuminanceReduced) private var systemLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSettings = false

    private var effectiveLuminanceReduced: Bool {
        #if DEBUG
        if WatchQA.current?.luminanceReduced == true { return true }
        #endif
        return systemLuminanceReduced
    }

    private var fixedQADate: Date? {
        #if DEBUG
        return WatchQA.current?.fixedDate
        #else
        return nil
        #endif
    }

    private var displayState: WatchFaceDisplayState {
        model.faceDisplayState(isLuminanceReduced: effectiveLuminanceReduced)
    }

    var body: some View {
        ZStack {
            switch displayState {
            case .alwaysOn:
                WatchAlwaysOnFaceView(
                    model: model,
                    fixedDate: fixedQADate
                )
                .transition(.opacity)
            case .activeSurface:
                WatchActiveFaceView(
                    model: model,
                    fixedDate: fixedQADate,
                    onOpenSettings: { showSettings = true }
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 0.98)))
            case .idleClock:
                WatchIdleClockFaceView(
                    model: model,
                    fixedDate: fixedQADate,
                    onOpenSettings: { showSettings = true }
                )
                .transition(reduceMotion ? .opacity : .opacity.combined(with: .scale(scale: 1.01)))
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.24), value: displayState)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                WatchSettingsView(model: model)
            }
        }
    }
}

// MARK: - State 1: Wrist Raised (Idle) — Full-Bleed Cosmic Pip Clock

struct WatchIdleClockFaceView: View {
    @ObservedObject var model: WatchVoiceModel
    let fixedDate: Date?
    let onOpenSettings: () -> Void

    @State private var crownValue: Double = 0

    private var dockItems: [WatchFaceDockItem] {
        let qaHint: String?
        #if DEBUG
        qaHint = WatchQA.current?.dockHint
        #else
        qaHint = nil
        #endif
        return WatchFaceDockItem.build(
            surfaces: model.surfaces,
            duplexReady: model.duplexReady,
            workingTabCount: model.workingTabCount,
            totalTabCount: model.totalTabCount,
            lastReply: model.reply,
            fallbackReason: model.duplexFallbackReason,
            qaDockHint: qaHint
        )
    }

    private var selectedIndex: Int {
        guard !dockItems.isEmpty else { return 0 }
        return min(max(0, Int(crownValue.rounded())), dockItems.count - 1)
    }

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let clockFontSize = min(46, max(34, height * 0.21))
            let pipSize = min(66, max(50, height * 0.29))

            ZStack {
                WatchCosmicBackdropView(tint: .cantripAccent)

                VStack(spacing: 0) {
                    idleTopBar
                        .padding(.top, 8)
                        .padding(.horizontal, 12)

                    TimelineView(.periodic(from: .now, by: 1.0)) { timeline in
                        let now = fixedDate ?? timeline.date
                        let parts = WatchFaceFormatter.clockComponents(now)
                        Text("\(parts.hour):\(parts.minute)")
                            .font(.system(size: clockFontSize, weight: .bold, design: .rounded).monospacedDigit())
                            .foregroundStyle(.white)
                            .shadow(color: Color.cantripAccent.opacity(0.32), radius: 10, y: 0)
                            .lineLimit(1)
                            .minimumScaleFactor(0.75)
                            .onLongPressGesture(minimumDuration: 0.45) {
                                onOpenSettings()
                            }
                    }
                    .padding(.top, 1)

                    Spacer(minLength: 2)

                    Button(action: model.micTapped) {
                        VStack(spacing: 2) {
                            WatchMascotView(
                                mood: model.mascotMood,
                                level: model.level,
                                size: pipSize
                            )
                            Text(model.duplexFallbackReason != nil ? "Tap Pip · Fallback active" : "Tap Pip to talk")
                                .font(.system(size: 10.5, weight: .medium, design: .rounded))
                                .foregroundStyle(
                                    model.duplexFallbackReason != nil
                                        ? Color.orange.opacity(0.92)
                                        : Color.white.opacity(0.68)
                                )
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Talk to Familiar with Pip")
                    .accessibilityHint("Starts a live full-duplex voice conversation with Familiar.")

                    Spacer(minLength: 4)

                    if !dockItems.isEmpty {
                        WatchFaceDockCard(
                            item: dockItems[selectedIndex],
                            selectedIndex: selectedIndex,
                            totalCount: dockItems.count,
                            onTap: { handleDockAction(dockItems[selectedIndex].action) }
                        )
                        .padding(.horizontal, 8)
                        .padding(.bottom, 6)
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .ignoresSafeArea(.container, edges: .bottom)
        .focusable(true)
        .digitalCrownRotation(
            $crownValue,
            from: 0,
            through: Double(max(0, dockItems.count - 1)),
            by: 1,
            sensitivity: .low,
            isContinuous: false,
            isHapticFeedbackEnabled: true
        )
        .onChange(of: dockItems.count) { _, newCount in
            if crownValue > Double(max(0, newCount - 1)) {
                crownValue = Double(max(0, newCount - 1))
            }
        }
    }

    private var idleTopBar: some View {
        TimelineView(.everyMinute) { timeline in
            let now = fixedDate ?? timeline.date
            HStack(spacing: 6) {
                Text(WatchFaceFormatter.dateLabel(now, dotSeparator: false))
                    .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                    .tracking(0.6)
                    .foregroundStyle(Color.white.opacity(0.64))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Button(action: onOpenSettings) {
                    let pillText = WatchFaceFormatter.statusPillText(
                        workingTabCount: model.workingTabCount,
                        totalTabCount: model.totalTabCount,
                        duplexReady: model.duplexReady
                    )
                    let dotColor: Color = model.duplexReady
                        ? Color(red: 0.25, green: 0.90, blue: 0.72)
                        : (model.workingTabCount > 0 ? Color.cantripAccent : Color.white.opacity(0.55))
                    HStack(spacing: 4) {
                        Circle()
                            .fill(dotColor)
                            .frame(width: 5, height: 5)
                        Text(pillText)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.3)
                            .foregroundStyle(Color(red: 0.74, green: 0.96, blue: 0.92))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        Color(red: 0.08, green: 0.22, blue: 0.24).opacity(0.78),
                        in: Capsule()
                    )
                    .overlay(
                        Capsule()
                            .strokeBorder(Color(red: 0.26, green: 0.84, blue: 0.76).opacity(0.32), lineWidth: 0.75)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Cantrip status and settings")
            }
        }
    }

    private func handleDockAction(_ action: WatchFaceDockItem.Action) {
        switch action {
        case .openSurface, .openConversation:
            model.openCardMode()
        case .startVoice:
            model.micTapped()
        case .openSettings:
            onOpenSettings()
        }
    }
}

private struct WatchFaceDockCard: View {
    let item: WatchFaceDockItem
    let selectedIndex: Int
    let totalCount: Int
    let onTap: () -> Void

    var body: some View {
        Button(action: onTap) {
            HStack(spacing: 6) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(item.eyebrow)
                        .font(.system(size: 8.5, weight: .bold, design: .rounded))
                        .tracking(0.3)
                        .foregroundStyle(Color(red: 0.69, green: 0.61, blue: 0.98))
                        .lineLimit(1)
                    Text(item.title)
                        .font(.system(size: 11.5, weight: .semibold, design: .rounded))
                        .foregroundStyle(.white.opacity(0.94))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                if totalCount > 1 {
                    let shownDots = min(totalCount, 4)
                    let activeDot = min(selectedIndex, shownDots - 1)
                    VStack(spacing: 2.5) {
                        ForEach(0..<shownDots, id: \.self) { idx in
                            Capsule()
                                .fill(idx == activeDot ? Color.cantripAccent : Color.white.opacity(0.28))
                                .frame(width: 3, height: idx == activeDot ? 9 : 3)
                        }
                    }
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 7)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                Color(red: 0.14, green: 0.11, blue: 0.26).opacity(0.86),
                in: RoundedRectangle(cornerRadius: 13, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 13, style: .continuous)
                    .strokeBorder(Color.cantripAccent.opacity(0.28), lineWidth: 0.75)
            )
        }
        .buttonStyle(.plain)
    }
}

// MARK: - State 2: Active Voice / Morphing Interactive Watch Surface Card Mode

struct WatchActiveFaceView: View {
    @ObservedObject var model: WatchVoiceModel
    let fixedDate: Date?
    let onOpenSettings: () -> Void

    private var ambientTint: Color {
        if model.hasPendingApproval { return Color(red: 0.88, green: 0.56, blue: 0.16) }
        if model.isDuplexLive { return Color(red: 0.20, green: 0.74, blue: 0.84) }
        if model.phase == .listening { return Color(red: 0.86, green: 0.28, blue: 0.42) }
        return .cantripAccent
    }

    private var statusBadge: (label: String, color: Color) {
        if model.hasPendingApproval { return ("NEEDS APPROVAL", Color(red: 1.0, green: 0.72, blue: 0.26)) }
        if model.isDuplexConnecting { return ("CONNECTING", Color.cantripAccent) }
        if model.isDuplexLive {
            switch model.phase {
            case .speaking: return ("SPEAKING", Color(red: 0.30, green: 0.88, blue: 0.82))
            case .thinking: return ("THINKING", Color(red: 0.99, green: 0.78, blue: 0.32))
            default: return ("FAMILIAR", Color(red: 0.28, green: 0.90, blue: 0.68))
            }
        }
        if model.duplexFallbackReason != nil && model.phase != .ready {
            return ("FALLBACK", .orange)
        }
        switch model.phase {
        case .listening: return ("LISTENING", Color(red: 0.98, green: 0.36, blue: 0.46))
        case .sending: return ("SENDING", .cantripAccent)
        case .thinking: return ("THINKING", Color(red: 0.99, green: 0.78, blue: 0.32))
        case .speaking: return ("SPEAKING", Color(red: 0.32, green: 0.84, blue: 0.82))
        case .failed: return ("ERROR", .orange)
        case .ready: return ("CARDS", .cantripAccent)
        }
    }

    private var headlineQuote: String {
        if let transcript = model.transcript, !transcript.isEmpty {
            return "\"\(transcript)\""
        }
        if let delegation = model.duplexDelegation, !delegation.isEmpty {
            return delegation
        }
        if model.isDuplexConnecting {
            return "Connecting to Familiar…"
        }
        if model.isDuplexLive {
            switch model.phase {
            case .speaking: return model.reply ?? "Familiar is speaking…"
            case .thinking: return "Familiar is thinking…"
            default: return "Listening to you…"
            }
        }
        if model.hasPendingApproval, let top = model.surfaces.first(where: \.isPendingApprovalOrQuestion) {
            return "\"\(top.title)\""
        }
        return model.phase == .ready ? "Tap Pip to talk" : model.phase.title
    }

    private var showWaveform: Bool {
        model.isDuplexLive || model.isDuplexConnecting
            || model.phase == .listening || model.phase == .speaking
            || model.hasPendingApproval
    }

    var body: some View {
        ZStack {
            WatchCosmicBackdropView(tint: ambientTint, showStars: false)

            VStack(spacing: 3) {
                activeTopHeader
                    .padding(.top, 2)
                    .padding(.horizontal, 10)

                ScrollViewReader { proxy in
                    ScrollView {
                        VStack(spacing: 6) {
                            activeVoiceStrip

                            if let reason = model.duplexFallbackReason, !reason.isEmpty {
                                diagnosticFallbackBanner(reason)
                            }

                            if let feedback = model.surfaceFeedback, !feedback.isEmpty {
                                Text(feedback)
                                    .font(.caption2.weight(.semibold))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 10)
                                    .padding(.vertical, 4)
                                    .background(Color.cantripAccent.opacity(0.38), in: Capsule())
                                    .transition(.opacity)
                            }

                            if model.needsSetupAgain {
                                Button("Set Up Again") { model.setUp() }
                                    .disabled(model.isSettingUp)
                            }

                            if !model.surfaces.isEmpty {
                                VStack(spacing: 8) {
                                    ForEach(model.surfaces) { surface in
                                        WatchSurfaceCardView(
                                            surface: surface,
                                            isBusy: model.busySurfaceIDs.contains(surface.id),
                                            onApprove: { model.approveInput(requestID: $0) },
                                            onDeny: { model.denyInput(requestID: $0) },
                                            onSelectChoice: { sID, optID, reqID in
                                                model.selectChoice(surfaceID: sID, optionID: optID, requestID: reqID)
                                            },
                                            onToggle: { sID, actID, key, isOn in
                                                model.toggleControl(surfaceID: sID, actionID: actID, stateKey: key, isOn: isOn)
                                            },
                                            onStep: { sID, actID, key, value in
                                                model.stepControl(surfaceID: sID, actionID: actID, stateKey: key, value: value)
                                            },
                                            onInvokeAction: { sID, actID in
                                                model.invokeAction(surfaceID: sID, actionID: actID)
                                            },
                                            onDismiss: { model.dismissSurface(surfaceID: $0) },
                                            onVoiceReply: { model.micTapped() }
                                        )
                                        .id("surface-\(surface.id)")
                                    }
                                }
                            }

                            if model.isDuplexLive {
                                HStack(spacing: 8) {
                                    Button(action: model.toggleDuplexMute) {
                                        Label(model.duplexMuted ? "Unmute" : "Mute", systemImage: model.duplexMuted ? "mic.slash.fill" : "mic.fill")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(maxWidth: .infinity, minHeight: 28)
                                            .background(
                                                model.duplexMuted ? Color.orange : Color.white.opacity(0.14),
                                                in: Capsule()
                                            )
                                    }
                                    .buttonStyle(.plain)

                                    Button(role: .destructive, action: model.stopDuplex) {
                                        Label("End", systemImage: "phone.down.fill")
                                            .font(.system(size: 10.5, weight: .bold))
                                            .foregroundStyle(.white)
                                            .frame(maxWidth: .infinity, minHeight: 28)
                                            .background(Color.red.opacity(0.84), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                            } else if model.phase == .speaking {
                                Button(action: model.stopSpeaking) {
                                    Label("Stop Speaking", systemImage: "speaker.slash.fill")
                                        .font(.caption2.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            if model.reply != nil || (model.surfaces.isEmpty && model.transcript != nil) {
                                WatchConversation(transcript: model.surfaces.isEmpty ? model.transcript : nil, reply: model.reply)
                                    .id(WatchConversation.scrollID)
                            }

                            Text(footerHintText)
                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.54))
                                .multilineTextAlignment(.center)
                                .padding(.top, 1)
                                .padding(.bottom, 10)
                        }
                        .padding(.horizontal, 6)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: model.surfaces.first?.id) { _, topID in
                        guard let topID else { return }
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("surface-\(topID)", anchor: .top)
                        }
                    }
                }
            }
        }
        .ignoresSafeArea(.container, edges: .bottom)
    }

    private var activeTopHeader: some View {
        TimelineView(.everyMinute) { timeline in
            let now = fixedDate ?? timeline.date
            let parts = WatchFaceFormatter.clockComponents(now)
            let badge = statusBadge
            HStack(spacing: 6) {
                Button {
                    if !model.hasPendingApproval {
                        model.returnToClockFace()
                    }
                } label: {
                    Text("\(parts.hour):\(parts.minute)")
                        .font(.system(size: 13.5, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.white)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Clock \(parts.hour):\(parts.minute). Tap to return to Watch Face.")

                Spacer(minLength: 4)

                if !model.hasPendingApproval && !model.isDuplexLive && !model.isDuplexConnecting && model.phase == .ready {
                    Button {
                        model.returnToClockFace()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "clock")
                                .font(.system(size: 8.5, weight: .bold))
                            Text("CLOCK")
                                .font(.system(size: 9, weight: .bold, design: .rounded))
                        }
                        .foregroundStyle(.white.opacity(0.86))
                        .padding(.horizontal, 7)
                        .padding(.vertical, 3)
                        .background(Color.white.opacity(0.14), in: Capsule())
                    }
                    .buttonStyle(.plain)
                } else {
                    HStack(spacing: 4) {
                        Circle()
                            .fill(badge.color)
                            .frame(width: 5, height: 5)
                        Text(badge.label)
                            .font(.system(size: 8.5, weight: .bold, design: .rounded))
                            .tracking(0.3)
                            .foregroundStyle(badge.color)
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(badge.color.opacity(0.18), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(badge.color.opacity(0.36), lineWidth: 0.75)
                    )
                    .onLongPressGesture(minimumDuration: 0.45) {
                        onOpenSettings()
                    }
                }
            }
        }
    }

    private var activeVoiceStrip: some View {
        HStack(alignment: .center, spacing: 7) {
            Button(action: model.micTapped) {
                ZStack {
                    WatchMascotView(mood: model.mascotMood, level: model.level, size: 32, compactHalo: true)
                    if model.phase == .sending || model.isDuplexConnecting {
                        Circle()
                            .fill(Color.black.opacity(0.45))
                            .frame(width: 32, height: 32)
                        ProgressView().controlSize(.mini)
                    }
                }
            }
            .buttonStyle(.plain)
            .disabled(model.phase == .sending)
            .accessibilityLabel(model.isDuplexLive ? "Interrupt or stop Familiar" : "Talk to Familiar")

            VStack(alignment: .leading, spacing: 2) {
                Text(headlineQuote)
                    .font(.system(size: 11, weight: .semibold, design: .rounded))
                    .foregroundStyle(.white.opacity(0.95))
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)

                if showWaveform {
                    WatchAudioWaveformView(
                        level: model.level,
                        isActive: model.isDuplexLive || model.phase == .listening || model.phase == .speaking,
                        tint: model.hasPendingApproval
                            ? Color(red: 0.56, green: 0.76, blue: 1.0)
                            : Color(red: 0.36, green: 0.88, blue: 0.94)
                    )
                }
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 2)
    }

    private func diagnosticFallbackBanner(_ reason: String) -> some View {
        HStack(spacing: 6) {
            Image(systemName: "exclamationmark.triangle.fill")
                .font(.system(size: 10))
                .foregroundStyle(.orange)
            Text("Fallback: \(reason)")
                .font(.system(size: 10, weight: .semibold))
                .foregroundStyle(.orange)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 2)
            Button {
                model.dismissFallbackBanner()
            } label: {
                Image(systemName: "xmark")
                    .font(.system(size: 9, weight: .bold))
                    .foregroundStyle(.orange.opacity(0.85))
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Dismiss fallback notice")
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.orange.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.4), lineWidth: 0.75)
        )
    }

    private var footerHintText: String {
        if model.hasPendingApproval {
            return "Or just say \"approve\" · returns to clock after"
        }
        if model.isDuplexLive {
            return "Familiar full-duplex · tap Pip to interrupt"
        }
        return "Tap clock above to return to Watch Face"
    }
}

// MARK: - State 3: Wrist Down — True OLED Always-On Display

struct WatchAlwaysOnFaceView: View {
    @ObservedObject var model: WatchVoiceModel
    let fixedDate: Date?

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            TimelineView(.everyMinute) { timeline in
                let now = fixedDate ?? timeline.date
                let parts = WatchFaceFormatter.clockComponents(now)
                let statusLine = WatchFaceFormatter.alwaysOnStatusLine(
                    hasPendingApproval: model.hasPendingApproval,
                    isDuplexLive: model.isDuplexLive,
                    workingTabCount: model.workingTabCount,
                    totalTabCount: model.totalTabCount,
                    duplexReady: model.duplexReady
                )

                VStack(spacing: 0) {
                    Text(WatchFaceFormatter.dateLabel(now, dotSeparator: true))
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(Color.white.opacity(0.42))
                        .padding(.top, 10)

                    HStack(spacing: 1) {
                        Text(parts.hour)
                        Text(":")
                            .foregroundStyle(Color.white.opacity(0.36))
                        Text(parts.minute)
                    }
                    .font(.system(size: 46, weight: .ultraLight, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.68))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.top, 2)

                    Spacer(minLength: 4)

                    WatchSleepyPipWireframeView(size: 58)

                    Spacer(minLength: 6)

                    VStack(spacing: 3) {
                        Text(statusLine)
                            .font(.system(size: 10.5, weight: .regular, design: .rounded))
                            .foregroundStyle(
                                model.hasPendingApproval
                                    ? Color.orange.opacity(0.72)
                                    : Color.white.opacity(0.48)
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text("✦ Tap or raise to wake Pip")
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(Color(red: 0.84, green: 0.68, blue: 0.34).opacity(0.74))
                            .lineLimit(1)
                    }
                    .padding(.bottom, 12)
                }
                .padding(.horizontal, 10)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("Cantrip Always-On Display")
    }
}

// MARK: - Cosmic Radial Backdrop (Wrist Raised)

private struct WatchCosmicBackdropView: View {
    let tint: Color
    var showStars: Bool = true

    private static let stars: [(x: Double, y: Double, r: Double, a: Double)] = [
        (0.18, 0.34, 1.1, 0.28),
        (0.84, 0.28, 1.0, 0.22),
        (0.24, 0.64, 1.2, 0.24),
        (0.79, 0.60, 1.3, 0.26),
        (0.68, 0.42, 0.9, 0.18),
        (0.32, 0.48, 0.9, 0.16),
    ]

    var body: some View {
        ZStack {
            Color(red: 0.03, green: 0.025, blue: 0.06)
            RadialGradient(
                colors: [
                    tint.opacity(0.30),
                    tint.opacity(0.10),
                    Color.clear,
                ],
                center: UnitPoint(x: 0.5, y: 0.42),
                startRadius: 8,
                endRadius: 120
            )
            if showStars {
                Canvas { context, size in
                    for star in Self.stars {
                        let rect = CGRect(
                            x: star.x * size.width - star.r,
                            y: star.y * size.height - star.r,
                            width: star.r * 2,
                            height: star.r * 2
                        )
                        context.fill(Path(ellipseIn: rect), with: .color(.white.opacity(star.a)))
                    }
                }
            }
        }
        .ignoresSafeArea()
    }
}
