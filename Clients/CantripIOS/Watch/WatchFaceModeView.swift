import SwiftUI

// Full-Screen Watch Companion Mode for CantripWatch:
// 1. Wrist Raised (Idle): full-screen edge-to-edge animated Pip mascot (tap anywhere on Pip to
//    start Familiar full-duplex voice) with only a small corner Settings icon — no bottom panels.
// 2. Active Voice / Full-Duplex: Pip remains full-screen reacting smoothly to listening, thinking,
//    and speaking audio levels, with a Mute button in the bottom-left corner and an End button in
//    the bottom-right corner.
// 3. Urgent Interactive Surface: morphs cleanly into Approve/Deny or interactive Watch Surface
//    cards whenever an approval or active surface arrives, gliding back to full-screen Pip once
//    resolved or dismissed.
// 4. Wrist Down Always-On Display (isLuminanceReduced): pure OLED black (#000000), ultra-thin
//    legible clock digits, minimal sleepy wireframe Pip, and subtle dimmed status line.

// MARK: - Pure State Machine & Corner Layout Metrics (Unit-Tested)

enum WatchFaceDisplayState: Equatable {
    case idleClock
    case activeVoice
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
        if hasPendingApproval { return .activeSurface }
        if hasExpandedSurface && hasActiveSurfaces { return .activeSurface }
        if isDuplexLive || isDuplexConnecting || phase != .ready { return .activeVoice }
        return .idleClock
    }
}

/// Responsive corner-button geometry calibrated for 40mm/41mm/42mm/44mm/45mm/46mm/Ultra displays.
/// Keeps Settings (idle bottom-right) and Mute/End (duplex bottom-left & bottom-right) concentric
/// with watchOS rounded screen corners, comfortably tappable, and completely free of clipping.
struct WatchCornerButtonMetrics: Equatable {
    let screenSize: CGSize
    let settingsDiameter: CGFloat
    let duplexDiameter: CGFloat
    let horizontalInset: CGFloat
    let bottomInset: CGFloat
    let topStatusInset: CGFloat
    let estimatedCornerRadius: CGFloat

    init(screenSize: CGSize) {
        self.screenSize = screenSize
        let w = screenSize.width
        let h = screenSize.height
        self.settingsDiameter = min(38, max(34, (w * 0.18).rounded()))
        self.duplexDiameter = min(44, max(38, (w * 0.21).rounded()))
        self.horizontalInset = min(16, max(12, (w * 0.072).rounded()))
        self.bottomInset = min(16, max(12, (h * 0.060).rounded()))
        self.topStatusInset = min(18, max(12, (h * 0.062).rounded()))
        self.estimatedCornerRadius = w * 0.215
    }

    var settingsFrame: CGRect {
        CGRect(
            x: screenSize.width - horizontalInset - settingsDiameter,
            y: screenSize.height - bottomInset - settingsDiameter,
            width: settingsDiameter,
            height: settingsDiameter
        )
    }

    var muteFrame: CGRect {
        CGRect(
            x: horizontalInset,
            y: screenSize.height - bottomInset - duplexDiameter,
            width: duplexDiameter,
            height: duplexDiameter
        )
    }

    var endFrame: CGRect {
        CGRect(
            x: screenSize.width - horizontalInset - duplexDiameter,
            y: screenSize.height - bottomInset - duplexDiameter,
            width: duplexDiameter,
            height: duplexDiameter
        )
    }

    /// Minimum radial clearance (in points) between a circular corner button and the rounded
    /// Watch display bezel. Positive values guarantee zero corner clipping.
    func cornerClearance(for buttonFrame: CGRect) -> CGFloat {
        let r = min(buttonFrame.width, buttonFrame.height) * 0.5
        let cx = buttonFrame.midX
        let cy = buttonFrame.midY
        let R = estimatedCornerRadius
        let edgeClearance = min(
            buttonFrame.minX,
            screenSize.width - buttonFrame.maxX,
            buttonFrame.minY,
            screenSize.height - buttonFrame.maxY
        )
        let arcCenter: CGPoint?
        if cx < R && cy > screenSize.height - R {
            arcCenter = CGPoint(x: R, y: screenSize.height - R)
        } else if cx > screenSize.width - R && cy > screenSize.height - R {
            arcCenter = CGPoint(x: screenSize.width - R, y: screenSize.height - R)
        } else {
            arcCenter = nil
        }
        guard let ac = arcCenter else { return edgeClearance }
        let dist = hypot(cx - ac.x, cy - ac.y)
        return min(edgeClearance, R - (dist + r))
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

/// Pure, unit-tested visual presentation model for Always-On Display (`isLuminanceReduced == true`).
/// Keeps Luma or any host-synced mascot full-screen on pure `#000000` OLED in Pendant mode with
/// reduced brightness/saturation, zero high-frequency animation, and clear idle vs. live-voice cues.
struct WatchAlwaysOnAppearance: Equatable {
    enum Style: Equatable {
        case pendantFullScreen
        case classicClock
    }

    enum VoiceStatus: Equatable {
        case idle
        case connecting
        case listening
        case thinking
        case speaking
        case muted
        case approvalWaiting
    }

    let style: Style
    let voiceStatus: VoiceStatus
    let isLiveVoice: Bool
    let mascotMood: WatchMascotMood
    let mascotOpacity: Double
    let mascotSaturation: Double
    let badgeText: String?
    let badgeAccent: Color
    let bottomCaption: String
    let showsLivePerimeterGlow: Bool
    let usesPureBlackBackdrop: Bool
    let allowsHighFrequencyAnimation: Bool

    static func resolve(
        pendantAlwaysOnEnabled: Bool,
        mascotName: String,
        isDuplexLive: Bool,
        isDuplexConnecting: Bool,
        duplexMuted: Bool,
        phase: WatchVoiceModel.Phase,
        hasPendingApproval: Bool,
        workingTabCount: Int,
        totalTabCount: Int,
        duplexReady: Bool
    ) -> Self {
        let style: Style = pendantAlwaysOnEnabled ? .pendantFullScreen : .classicClock

        let voiceStatus: VoiceStatus
        if hasPendingApproval {
            voiceStatus = .approvalWaiting
        } else if isDuplexConnecting {
            voiceStatus = .connecting
        } else if isDuplexLive {
            if duplexMuted {
                voiceStatus = .muted
            } else {
                switch phase {
                case .speaking: voiceStatus = .speaking
                case .thinking, .sending: voiceStatus = .thinking
                default: voiceStatus = .listening
                }
            }
        } else {
            switch phase {
            case .listening: voiceStatus = .listening
            case .sending, .thinking: voiceStatus = .thinking
            case .speaking: voiceStatus = .speaking
            default: voiceStatus = .idle
            }
        }

        let isLiveVoice = [.connecting, .listening, .thinking, .speaking, .muted].contains(voiceStatus)

        let mascotMood: WatchMascotMood
        let opacity: Double
        let saturation: Double
        let badgeText: String?
        let badgeAccent: Color
        let bottomCaption: String
        let showsGlow: Bool

        switch voiceStatus {
        case .approvalWaiting:
            mascotMood = .waitingForApproval
            opacity = 0.64
            saturation = 0.85
            badgeText = "APPROVAL"
            badgeAccent = Color(red: 1.0, green: 0.68, blue: 0.24)
            bottomCaption = "Approval waiting · Tap to review"
            showsGlow = true

        case .speaking:
            mascotMood = .speaking
            opacity = 0.68
            saturation = 0.90
            badgeText = "LIVE · SPEAKING"
            badgeAccent = Color(red: 0.30, green: 0.88, blue: 0.82)
            bottomCaption = "\(mascotName) speaking"
            showsGlow = true

        case .listening:
            mascotMood = .listening
            opacity = 0.66
            saturation = 0.88
            badgeText = "LIVE · LISTENING"
            badgeAccent = Color(red: 0.28, green: 0.90, blue: 0.68)
            bottomCaption = "Voice live · Tap to wake"
            showsGlow = true

        case .thinking:
            mascotMood = .thinking
            opacity = 0.64
            saturation = 0.84
            badgeText = "LIVE · THINKING"
            badgeAccent = Color(red: 0.99, green: 0.78, blue: 0.32)
            bottomCaption = "\(mascotName) thinking…"
            showsGlow = true

        case .connecting:
            mascotMood = .thinking
            opacity = 0.58
            saturation = 0.78
            badgeText = "CONNECTING"
            badgeAccent = .cantripAccent
            bottomCaption = "Connecting voice…"
            showsGlow = true

        case .muted:
            mascotMood = .idle
            opacity = 0.46
            saturation = 0.55
            badgeText = "LIVE · MUTED"
            badgeAccent = Color(red: 0.96, green: 0.56, blue: 0.16)
            bottomCaption = "Mic muted · Tap to unmute"
            showsGlow = true

        case .idle:
            mascotMood = .idle
            opacity = 0.52
            saturation = 0.72
            badgeText = nil
            badgeAccent = Color(red: 0.36, green: 0.91, blue: 0.86)
            if workingTabCount > 0 {
                bottomCaption = "\(mascotName) · \(workingTabCount) \(workingTabCount == 1 ? "tab" : "tabs") working"
            } else if duplexReady {
                bottomCaption = "\(mascotName) · Ready"
            } else {
                bottomCaption = "\(mascotName) · Standby"
            }
            showsGlow = false
        }

        return WatchAlwaysOnAppearance(
            style: style,
            voiceStatus: voiceStatus,
            isLiveVoice: isLiveVoice,
            mascotMood: mascotMood,
            mascotOpacity: opacity,
            mascotSaturation: saturation,
            badgeText: badgeText,
            badgeAccent: badgeAccent,
            bottomCaption: bottomCaption,
            showsLivePerimeterGlow: showsGlow,
            usesPureBlackBackdrop: true,
            allowsHighFrequencyAnimation: false
        )
    }
}

// MARK: - Root Full-Screen Watch Face Container

struct WatchFaceModeContainerView: View {
    @ObservedObject var model: WatchVoiceModel
    var allowAlwaysOn: Bool = true
    @Environment(\.isLuminanceReduced) private var systemLuminanceReduced
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var showSettings = false

    private var effectiveLuminanceReduced: Bool {
        guard allowAlwaysOn else { return false }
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
        WatchFaceDisplayState.resolve(
            isLuminanceReduced: effectiveLuminanceReduced,
            isDuplexLive: model.isDuplexLive,
            isDuplexConnecting: model.isDuplexConnecting,
            phase: model.phase,
            hasPendingApproval: model.hasPendingApproval,
            hasExpandedSurface: model.isCardModeExpanded,
            hasActiveSurfaces: model.hasActiveSurfaces
        )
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
            case .activeVoice:
                WatchActiveVoiceFaceView(
                    model: model,
                    onOpenSettings: { showSettings = true }
                )
                .transition(.opacity)
            case .idleClock:
                WatchIdleClockFaceView(
                    model: model,
                    onOpenSettings: { showSettings = true }
                )
                .transition(.opacity)
            }
        }
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: displayState)
        .toolbar(.hidden, for: .navigationBar)
        .sheet(isPresented: $showSettings) {
            NavigationStack {
                WatchSettingsView(model: model)
            }
        }
    }
}

// MARK: - State 1: Wrist Raised (Idle) — Full-Screen Pip + Small Corner Settings Icon

struct WatchIdleClockFaceView: View {
    @ObservedObject var model: WatchVoiceModel
    let onOpenSettings: () -> Void

    var body: some View {
        GeometryReader { geo in
            let metrics = WatchCornerButtonMetrics(screenSize: geo.size)
            ZStack {
                // Full-screen tappable companion (Concept C Luma or host-synced dynamic mascot, no bottom dock panels).
                Button(action: model.micTapped) {
                    WatchFullScreenMascotView(
                        mood: model.mascotMood,
                        level: model.level,
                        hostMascot: model.activeMascotSummary,
                        hostSprite: model.activeMascotSprite
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Talk to \(model.mascotName)")
                .accessibilityHint("Starts a live full-duplex voice conversation with \(model.mascotName).")

                // Bottom-right small Settings icon button respecting rounded Watch corners.
                VStack {
                    Spacer(minLength: 0)
                    HStack {
                        Spacer(minLength: 0)
                        Button(action: onOpenSettings) {
                            ZStack(alignment: .topTrailing) {
                                Image(systemName: "gearshape.fill")
                                    .font(.system(size: max(14, metrics.settingsDiameter * 0.44), weight: .semibold))
                                    .foregroundStyle(.white.opacity(0.92))
                                    .frame(width: metrics.settingsDiameter, height: metrics.settingsDiameter)
                                    .background(Color.black.opacity(0.54), in: Circle())
                                    .overlay(
                                        Circle()
                                            .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.9)
                                    )
                                    .shadow(color: Color.black.opacity(0.45), radius: 5, y: 2)

                                if model.duplexFallbackReason != nil {
                                    Circle()
                                        .fill(Color.orange)
                                        .frame(width: 7, height: 7)
                                        .overlay(Circle().stroke(Color.black, lineWidth: 1))
                                        .offset(x: -1, y: 1)
                                }
                            }
                            .contentShape(Circle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Settings")
                        .accessibilityIdentifier("watch.idle.settings")
                    }
                    .padding(.horizontal, metrics.horizontalInset)
                    .padding(.bottom, metrics.bottomInset)
                }
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }
}

// MARK: - State 2: Active Full-Duplex / Voice — Full-Screen Pip + Corner Mute & End Buttons

struct WatchActiveVoiceFaceView: View {
    @ObservedObject var model: WatchVoiceModel
    let onOpenSettings: () -> Void

    private var statusBadge: (label: String, color: Color) {
        if model.isDuplexConnecting { return ("CONNECTING", .cantripAccent) }
        if model.isDuplexLive {
            if model.duplexMuted { return ("MUTED", .orange) }
            switch model.phase {
            case .speaking: return ("SPEAKING", Color(red: 0.30, green: 0.88, blue: 0.82))
            case .thinking: return ("THINKING", Color(red: 0.99, green: 0.78, blue: 0.32))
            default: return ("LIVE", Color(red: 0.28, green: 0.90, blue: 0.68))
            }
        }
        switch model.phase {
        case .listening: return ("LISTENING", Color(red: 0.98, green: 0.36, blue: 0.46))
        case .sending: return ("SENDING", .cantripAccent)
        case .thinking: return ("THINKING", Color(red: 0.99, green: 0.78, blue: 0.32))
        case .speaking: return ("SPEAKING", Color(red: 0.32, green: 0.84, blue: 0.82))
        case .failed: return ("ERROR", .orange)
        case .ready: return ("READY", .cantripAccent)
        }
    }

    private func handleMascotTap() {
        if model.isDuplexLive {
            if model.phase == .speaking {
                model.stopSpeaking()
            }
            return
        }
        if model.isDuplexConnecting { return }
        model.micTapped()
    }

    var body: some View {
        GeometryReader { geo in
            let metrics = WatchCornerButtonMetrics(screenSize: geo.size)
            let badge = statusBadge
            ZStack {
                // Full-screen animated companion responding live to voice mood & audio level.
                Button(action: handleMascotTap) {
                    WatchFullScreenMascotView(
                        mood: model.mascotMood,
                        level: model.level,
                        isMuted: model.duplexMuted,
                        isDuplexLive: model.isDuplexLive,
                        hostMascot: model.activeMascotSummary,
                        hostSprite: model.activeMascotSprite
                    )
                    .frame(width: geo.size.width, height: geo.size.height)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .disabled(model.phase == .sending)
                .accessibilityLabel(
                    model.isDuplexLive
                        ? (model.phase == .speaking ? "Interrupt \(model.mascotName)" : "\(model.mascotName) live duplex")
                        : (model.phase == .listening ? "Stop and send" : "Talk to \(model.mascotName)")
                )

                // Top-left minimal status pill opposite watchOS's native top-right clock.
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 5) {
                        if model.isDuplexConnecting || model.phase == .sending {
                            ProgressView()
                                .controlSize(.mini)
                                .tint(badge.color)
                        } else {
                            Circle()
                                .fill(badge.color)
                                .frame(width: 6, height: 6)
                        }
                        Text(badge.label)
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                            .tracking(0.35)
                            .foregroundStyle(.white.opacity(0.94))
                            .lineLimit(1)
                    }
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(Color.black.opacity(0.52), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(badge.color.opacity(0.45), lineWidth: 0.8)
                    )
                    .padding(.top, metrics.topStatusInset)
                    .padding(.leading, metrics.horizontalInset + 3)

                    if case .failed(let message) = model.phase, !model.isDuplexLive {
                        Text(message)
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .frame(maxWidth: .infinity)
                            .background(Color.orange.opacity(0.86), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
                            .padding(.horizontal, metrics.horizontalInset)
                    } else if let reason = model.duplexFallbackReason, !reason.isEmpty, !model.isDuplexLive {
                        HStack(spacing: 4) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .font(.system(size: 9))
                                .foregroundStyle(.orange)
                            Text("Fallback: \(reason)")
                                .font(.system(size: 9.5, weight: .semibold))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                            Button {
                                model.dismissFallbackBanner()
                            } label: {
                                Image(systemName: "xmark")
                                    .font(.system(size: 8.5, weight: .bold))
                                    .foregroundStyle(.orange.opacity(0.85))
                            }
                            .buttonStyle(.plain)
                            .accessibilityLabel("Dismiss fallback notice")
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.62), in: Capsule())
                        .overlay(Capsule().strokeBorder(Color.orange.opacity(0.45), lineWidth: 0.75))
                        .padding(.leading, metrics.horizontalInset)
                    }

                    Spacer(minLength: 0)

                    // Bottom corner controls: Mute (bottom-left) & End (bottom-right) during duplex.
                    bottomCornerControls(metrics: metrics)
                        .padding(.horizontal, metrics.horizontalInset)
                        .padding(.bottom, metrics.bottomInset)
                }
                .frame(width: geo.size.width, height: geo.size.height, alignment: .topLeading)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }

    @ViewBuilder
    private func bottomCornerControls(metrics: WatchCornerButtonMetrics) -> some View {
        let size = metrics.duplexDiameter
        let iconSize = max(16, size * 0.42)

        if model.isDuplexLive || model.isDuplexConnecting {
            HStack {
                Button(action: model.toggleDuplexMute) {
                    Image(systemName: model.duplexMuted ? "mic.slash.fill" : "mic.fill")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: size, height: size)
                        .background(
                            model.duplexMuted
                                ? Color(red: 0.96, green: 0.56, blue: 0.12)
                                : Color.black.opacity(0.58),
                            in: Circle()
                        )
                        .overlay(
                            Circle()
                                .strokeBorder(
                                    model.duplexMuted
                                        ? Color.white.opacity(0.45)
                                        : Color.white.opacity(0.30),
                                    lineWidth: 1.0
                                )
                        )
                        .shadow(color: Color.black.opacity(0.48), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .disabled(!model.isDuplexLive)
                .opacity(model.isDuplexLive ? 1.0 : 0.45)
                .accessibilityLabel(model.duplexMuted ? "Unmute" : "Mute")
                .accessibilityIdentifier("watch.duplex.mute")

                Spacer(minLength: 0)

                Button(role: .destructive, action: model.stopDuplex) {
                    Image(systemName: "phone.down.fill")
                        .font(.system(size: iconSize, weight: .semibold))
                        .foregroundStyle(.white)
                        .frame(width: size, height: size)
                        .background(Color(red: 0.92, green: 0.22, blue: 0.24), in: Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.28), lineWidth: 1.0)
                        )
                        .shadow(color: Color.black.opacity(0.48), radius: 6, y: 2)
                }
                .buttonStyle(.plain)
                .accessibilityLabel("End live duplex")
                .accessibilityIdentifier("watch.duplex.end")
            }
        } else {
            HStack {
                if model.phase.isFailure {
                    Button(action: model.micTapped) {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: iconSize, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: size, height: size)
                            .background(Color.cantripAccent.opacity(0.88), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1.0))
                            .shadow(color: Color.black.opacity(0.45), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Try again")
                }

                Spacer(minLength: 0)

                if model.phase == .listening {
                    Button(action: model.micTapped) {
                        Image(systemName: "stop.fill")
                            .font(.system(size: iconSize * 0.85, weight: .bold))
                            .foregroundStyle(.white)
                            .frame(width: size, height: size)
                            .background(Color(red: 0.92, green: 0.22, blue: 0.24), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 1.0))
                            .shadow(color: Color.black.opacity(0.45), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop and send")
                } else if model.phase == .speaking {
                    Button(action: model.stopSpeaking) {
                        Image(systemName: "speaker.slash.fill")
                            .font(.system(size: iconSize * 0.9, weight: .semibold))
                            .foregroundStyle(.white)
                            .frame(width: size, height: size)
                            .background(Color.black.opacity(0.60), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.30), lineWidth: 1.0))
                            .shadow(color: Color.black.opacity(0.45), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Stop speaking")
                } else if model.phase.isFailure {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape.fill")
                            .font(.system(size: max(14, metrics.settingsDiameter * 0.44), weight: .semibold))
                            .foregroundStyle(.white.opacity(0.92))
                            .frame(width: metrics.settingsDiameter, height: metrics.settingsDiameter)
                            .background(Color.black.opacity(0.54), in: Circle())
                            .overlay(Circle().strokeBorder(Color.white.opacity(0.28), lineWidth: 0.9))
                            .shadow(color: Color.black.opacity(0.45), radius: 5, y: 2)
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                }
            }
        }
    }
}

// MARK: - State 3: Urgent Interactive Watch Surfaces (Approve/Deny, Questions, Micro-Spaces)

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
            if model.duplexMuted { return ("MUTED", .orange) }
            switch model.phase {
            case .speaking: return ("SPEAKING", Color(red: 0.30, green: 0.88, blue: 0.82))
            case .thinking: return ("THINKING", Color(red: 0.99, green: 0.78, blue: 0.32))
            default: return ("FAMILIAR", Color(red: 0.28, green: 0.90, blue: 0.68))
            }
        }
        return ("SURFACE", .cantripAccent)
    }

    private var headlineQuote: String {
        if let transcript = model.transcript, !transcript.isEmpty {
            return "\"\(transcript)\""
        }
        if let delegation = model.duplexDelegation, !delegation.isEmpty {
            return delegation
        }
        if let topDecision = model.pendingDecisions.first {
            return topDecision.title
        }
        if model.hasPendingApproval, let top = model.surfaces.first(where: \.isPendingApprovalOrQuestion) {
            return top.title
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
                .ignoresSafeArea(.container, edges: .bottom)

            VStack(spacing: 4) {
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

                            if !model.pendingDecisions.isEmpty {
                                VStack(spacing: 8) {
                                    ForEach(model.pendingDecisions) { decision in
                                        WatchDecisionCardView(
                                            decision: decision,
                                            isBusy: model.busyDecisionIDs.contains(decision.id),
                                            onSelect: { optionID in
                                                model.resolveDecision(id: decision.id, optionID: optionID)
                                            }
                                        )
                                        .id("decision-\(decision.id)")
                                    }
                                }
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
                                            .frame(maxWidth: .infinity, minHeight: 30)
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
                                            .frame(maxWidth: .infinity, minHeight: 30)
                                            .background(Color.red.opacity(0.86), in: Capsule())
                                    }
                                    .buttonStyle(.plain)
                                }
                                .padding(.top, 2)
                            } else if model.phase == .speaking {
                                Button(action: model.stopSpeaking) {
                                    Label("Stop Speaking", systemImage: "speaker.slash.fill")
                                        .font(.caption2.weight(.semibold))
                                        .frame(maxWidth: .infinity)
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.mini)
                            }

                            Text(footerHintText)
                                .font(.system(size: 9.5, weight: .medium, design: .rounded))
                                .foregroundStyle(.white.opacity(0.54))
                                .multilineTextAlignment(.center)
                                .padding(.top, 2)
                                .padding(.bottom, 22)
                        }
                        .padding(.horizontal, 10)
                        .frame(maxWidth: .infinity)
                    }
                    .onChange(of: model.surfaces.first?.id) { _, topID in
                        guard let topID else { return }
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("surface-\(topID)", anchor: .top)
                        }
                    }
                    .onChange(of: model.surfacePresentationToken) { _, _ in
                        guard let topID = model.surfaces.first?.id else { return }
                        withAnimation(.easeOut(duration: 0.25)) {
                            proxy.scrollTo("surface-\(topID)", anchor: .top)
                        }
                    }
                }
            }
        }
    }

    private var activeTopHeader: some View {
        let badge = statusBadge
        return HStack(spacing: 6) {
            if !model.hasPendingApproval {
                Button {
                    model.isCardModeExpanded = false
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "chevron.left")
                            .font(.system(size: 8.5, weight: .bold))
                        Text(model.mascotName.uppercased())
                            .font(.system(size: 9.5, weight: .bold, design: .rounded))
                    }
                    .foregroundStyle(.white.opacity(0.92))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3.5)
                    .background(Color.white.opacity(0.16), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Back to full-screen \(model.mascotName)")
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

            Spacer(minLength: 4)
        }
    }

    private var activeVoiceStrip: some View {
        HStack(alignment: .center, spacing: 7) {
            Button(action: model.micTapped) {
                ZStack {
                    WatchMascotView(
                        mood: model.mascotMood,
                        level: model.level,
                        size: 30,
                        compactHalo: true,
                        hostMascot: model.activeMascotSummary,
                        hostSprite: model.activeMascotSprite
                    )
                    if model.phase == .sending || model.isDuplexConnecting {
                        Circle()
                            .fill(Color.black.opacity(0.45))
                            .frame(width: 30, height: 30)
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
            return "Approve or deny · returns to \(model.mascotName) after"
        }
        return "Tap ‹ \(model.mascotName) above to return to full screen"
    }
}

// MARK: - State 4: Dimmed Always-On Display (Pendant Full-Screen OLED + Classic Clock Fallback)

struct WatchAlwaysOnFaceView: View {
    @ObservedObject var model: WatchVoiceModel
    let fixedDate: Date?

    private var appearance: WatchAlwaysOnAppearance {
        WatchAlwaysOnAppearance.resolve(
            pendantAlwaysOnEnabled: model.pendantAlwaysOnEnabled,
            mascotName: model.mascotName,
            isDuplexLive: model.isDuplexLive,
            isDuplexConnecting: model.isDuplexConnecting,
            duplexMuted: model.duplexMuted,
            phase: model.phase,
            hasPendingApproval: model.hasPendingApproval,
            workingTabCount: model.workingTabCount,
            totalTabCount: model.totalTabCount,
            duplexReady: model.duplexReady
        )
    }

    var body: some View {
        let current = appearance
        TimelineView(.everyMinute) { timeline in
            let now = fixedDate ?? timeline.date
            if current.style == .pendantFullScreen {
                pendantBody(appearance: current)
            } else {
                classicClockBody(now: now)
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(
            current.isLiveVoice
                ? "\(model.mascotName) Always-On, \(current.bottomCaption)"
                : "\(model.mascotName) Always-On Display"
        )
    }

    /// Full-screen OLED pendant view: keeps Luma or any active host mascot large and recognizable
    /// on pure `#000000` with dimmed brightness/saturation, zero high-frequency animation, and clear
    /// live voice vs. idle visual indicators.
    private func pendantBody(appearance: WatchAlwaysOnAppearance) -> some View {
        GeometryReader { geo in
            let metrics = WatchCornerButtonMetrics(screenSize: geo.size)
            ZStack {
                Color.black.ignoresSafeArea()

                WatchPendantAlwaysOnMascotView(
                    mood: appearance.mascotMood,
                    isMuted: appearance.voiceStatus == .muted,
                    isDuplexLive: appearance.isLiveVoice,
                    opacity: appearance.mascotOpacity,
                    saturation: appearance.mascotSaturation,
                    hostMascot: model.activeMascotSummary,
                    hostSprite: model.activeMascotSprite
                )
                .frame(width: geo.size.width, height: geo.size.height)

                if appearance.showsLivePerimeterGlow {
                    RoundedRectangle(cornerRadius: metrics.estimatedCornerRadius, style: .continuous)
                        .strokeBorder(appearance.badgeAccent.opacity(0.38), lineWidth: 2.0)
                        .padding(2)
                        .allowsHitTesting(false)
                }

                VStack(spacing: 0) {
                    if let badgeText = appearance.badgeText {
                        HStack {
                            HStack(spacing: 5) {
                                Circle()
                                    .fill(appearance.badgeAccent.opacity(0.88))
                                    .frame(width: 6, height: 6)
                                Text(badgeText)
                                    .font(.system(size: 9.0, weight: .bold, design: .rounded))
                                    .tracking(0.35)
                                    .foregroundStyle(.white.opacity(0.80))
                                    .lineLimit(1)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3.5)
                            .background(Color.black.opacity(0.72), in: Capsule())
                            .overlay(
                                Capsule().strokeBorder(appearance.badgeAccent.opacity(0.45), lineWidth: 0.8)
                            )
                            Spacer(minLength: 0)
                        }
                        .padding(.top, metrics.topStatusInset)
                        .padding(.leading, metrics.horizontalInset + 3)
                    }

                    Spacer(minLength: 0)

                    HStack(spacing: 5) {
                        Circle()
                            .fill(
                                appearance.showsLivePerimeterGlow
                                    ? appearance.badgeAccent.opacity(0.82)
                                    : Color.white.opacity(0.36)
                            )
                            .frame(width: 5, height: 5)
                        Text(appearance.bottomCaption)
                            .font(.system(size: 10.0, weight: .medium, design: .rounded))
                            .foregroundStyle(
                                appearance.showsLivePerimeterGlow
                                    ? Color.white.opacity(0.74)
                                    : Color.white.opacity(0.52)
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    .padding(.horizontal, 10)
                    .padding(.vertical, 3.5)
                    .background(Color.black.opacity(0.72), in: Capsule())
                    .overlay(
                        Capsule().strokeBorder(
                            appearance.showsLivePerimeterGlow
                                ? appearance.badgeAccent.opacity(0.30)
                                : Color.white.opacity(0.14),
                            lineWidth: 0.6
                        )
                    )
                    .padding(.bottom, max(8, metrics.bottomInset * 0.7))
                }
                .frame(width: geo.size.width, height: geo.size.height)
            }
            .frame(width: geo.size.width, height: geo.size.height)
        }
        .ignoresSafeArea()
    }

    /// Classic compact clock + dimmed wireframe Always-On view (used when Pendant Always-On is off).
    private func classicClockBody(now: Date) -> some View {
        GeometryReader { geo in
            let height = geo.size.height
            let clockFontSize = min(46, max(34, height * 0.20))
            let pipSize = min(92, max(66, height * 0.36))
            let parts = WatchFaceFormatter.clockComponents(now)
            let statusLine = WatchFaceFormatter.alwaysOnStatusLine(
                hasPendingApproval: model.hasPendingApproval,
                isDuplexLive: model.isDuplexLive,
                workingTabCount: model.workingTabCount,
                totalTabCount: model.totalTabCount,
                duplexReady: model.duplexReady
            )

            ZStack {
                Color.black.ignoresSafeArea()

                VStack(spacing: 0) {
                    Text(WatchFaceFormatter.dateLabel(now, dotSeparator: true))
                        .font(.system(size: 10.5, weight: .medium, design: .rounded))
                        .tracking(1.1)
                        .foregroundStyle(Color.white.opacity(0.44))
                        .padding(.top, 6)

                    HStack(spacing: 1) {
                        Text(parts.hour)
                        Text(":")
                            .foregroundStyle(Color.white.opacity(0.38))
                        Text(parts.minute)
                    }
                    .font(.system(size: clockFontSize, weight: .ultraLight, design: .rounded).monospacedDigit())
                    .foregroundStyle(Color.white.opacity(0.72))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
                    .padding(.top, 1)

                    Spacer(minLength: 2)

                    WatchSleepyPipWireframeView(
                        size: pipSize,
                        hostMascot: model.activeMascotSummary,
                        hostSprite: model.activeMascotSprite
                    )
                    .frame(width: pipSize, height: pipSize)

                    Spacer(minLength: 4)

                    VStack(spacing: 2.5) {
                        Text(statusLine)
                            .font(.system(size: 10.5, weight: .regular, design: .rounded))
                            .foregroundStyle(
                                model.hasPendingApproval
                                    ? Color.orange.opacity(0.76)
                                    : Color.white.opacity(0.50)
                            )
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text("✦ Tap or raise to wake \(model.mascotName)")
                            .font(.system(size: 9.5, weight: .medium, design: .rounded))
                            .foregroundStyle(Color(red: 0.84, green: 0.68, blue: 0.34).opacity(0.74))
                            .lineLimit(1)
                    }
                    .padding(.bottom, 10)
                }
                .padding(.horizontal, 10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
    }
}

// MARK: - Cosmic Radial Backdrop (Urgent Surface Cards)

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
