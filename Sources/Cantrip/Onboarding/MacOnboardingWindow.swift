import AppKit
import CoreImage
import CoreImage.CIFilterBuiltins
import SwiftUI

/// Window controller hosting the hardened 3-step Mac First-Run Onboarding Wizard.
/// Shown automatically on genuine fresh installs and re-runnable anytime from Menu Bar / Settings › General.
@MainActor
final class MacOnboardingWindowController {
    static let shared = MacOnboardingWindowController()
    private var window: NSWindow?

    func show(isFirstRun: Bool = false) {
        if let existing = window {
            existing.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }
        let view = MacOnboardingWizardView(isFirstRun: isFirstRun) { [weak self] in
            self?.close()
        }
        let hosting = NSHostingController(rootView: view)
        let win = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 660, height: 600),
            styleMask: [.titled, .closable, .miniaturizable],
            backing: .buffered,
            defer: false
        )
        win.title = "Welcome to Cantrip"
        win.isReleasedWhenClosed = false
        win.center()
        win.contentViewController = hosting
        win.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
        window = win
    }

    func close() {
        window?.close()
        window = nil
    }
}

struct MacOnboardingWizardView: View {
    let isFirstRun: Bool
    let onFinish: () -> Void

    @ObservedObject private var settings = AppSettings.shared
    @StateObject private var pairing = MacOnboardingPairingController()

    @State private var step: Int = 1
    @State private var clis: [MacOnboardingBackendCandidate] = []
    @State private var localEndpoints: [MacOnboardingLocalProbe.DetectedEndpoint] = []
    @State private var isScanning = true
    @State private var selectedBackend: BackendKind = .claudeCode
    @State private var selectedLocalEndpoint: MacOnboardingLocalProbe.DetectedEndpoint?

    @State private var selectedPreset: MacOnboardingPreset = .personalAssistant
    @State private var optIns = MacOnboardingOptIns()
    @State private var actionBanner: String?
    @State private var step2Error: String?

    var body: some View {
        VStack(spacing: 0) {
            // Top bar: top-left Back button on Steps 2 & 3, step indicator, and explicit Finish Later.
            HStack {
                if step > 1 {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) { step -= 1 }
                    } label: {
                        Label("Back", systemImage: "chevron.left")
                    }
                    .buttonStyle(.borderless)
                    .accessibilityIdentifier("onboarding.back")
                } else {
                    Spacer().frame(width: 60)
                }
                Spacer()
                Text("Step \(step) of 3")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .accessibilityLabel("Onboarding step \(step) of 3")
                Spacer()
                Button("Finish later") {
                    MacOnboardingState.markDeferred()
                    onFinish()
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
                .accessibilityIdentifier("onboarding.finishLater")
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)

            Divider()

            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    switch step {
                    case 1: step1BackendDiscovery
                    case 2: step2StarterPreset
                    default: step3OptionalPairing
                    }
                }
                .padding(22)
            }

            Divider()

            // Footer actions
            HStack {
                if let actionBanner {
                    Text(actionBanner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                Spacer()
                if step == 1 {
                    Button("Continue") {
                        withAnimation(.easeInOut(duration: 0.15)) { step = 2 }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.next.step1")
                } else if step == 2 {
                    Button("Apply Preset & Continue") {
                        if applyStep2Preset() {
                            withAnimation(.easeInOut(duration: 0.15)) { step = 3 }
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.next.step2")
                } else {
                    Button(pairing.stage == .off ? "Skip for now" : "Done") {
                        MacOnboardingState.markCompleted()
                        onFinish()
                    }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.defaultAction)
                    .accessibilityIdentifier("onboarding.done")
                }
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
        .frame(minWidth: 620, minHeight: 560)
        .task {
            await runDiscovery()
        }
    }

    // MARK: - Step 1: Direct CLI & Localhost Model Detection

    private var step1BackendDiscovery: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Connect an AI backend")
                    .font(.title2.weight(.semibold))
                Text("Cantrip checks your PATH directly (no shell startup scripts, zero telemetry) and probes only 127.0.0.1:11434 and 127.0.0.1:8000 for local models.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            #if canImport(CantripCluster)
            HStack {
                Text("Already use Cantrip on another device at home?")
                    .font(.callout)
                Spacer()
                Button("Add This Mac to It…") {
                    Task {
                        do {
                            try await AdoptionScreen.shared.open()
                            AdoptionWindow.show()
                        } catch { actionBanner = (error as? SettingsManifestError)?.message ?? error.localizedDescription }
                    }
                }
                .accessibilityIdentifier("onboarding.adopt")
            }
            #endif

            if isScanning {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.small)
                    Text("Checking installed CLIs and local model endpoints…")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
            } else {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Installed CLIs")
                        .font(.headline)
                    ForEach(clis) { item in
                        HStack(spacing: 12) {
                            Image(systemName: selectedBackend == item.backend ? "checkmark.circle.fill" : "circle")
                                .foregroundStyle(selectedBackend == item.backend ? Color.accentColor : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                HStack(spacing: 6) {
                                    Text(item.name).font(.subheadline.weight(.medium))
                                    HStack(spacing: 4) {
                                        Circle()
                                            .fill(item.readiness == .ready ? Color.green : (item.readiness == .needsSignIn ? Color.orange : Color.secondary.opacity(0.5)))
                                            .frame(width: 7, height: 7)
                                            .accessibilityHidden(true)
                                        Text(item.statusText)
                                            .font(.caption.weight(.medium))
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                if let path = item.executablePath {
                                    Text(path).font(.caption2.monospaced()).foregroundStyle(.secondary)
                                } else {
                                    Text("Setup: \(item.setupCommand)").font(.caption2.monospaced()).foregroundStyle(.secondary)
                                }
                            }
                            Spacer()
                            if item.readiness != .ready {
                                Button("Copy Command") {
                                    NSPasteboard.general.clearContents()
                                    NSPasteboard.general.setString(item.setupCommand, forType: .string)
                                    actionBanner = "Copied `\(item.setupCommand)` to clipboard."
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            Button(selectedBackend == item.backend ? "Selected" : "Use") {
                                selectedBackend = item.backend
                                selectedLocalEndpoint = nil
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                            .disabled(item.readiness == .notInstalled)
                        }
                        .padding(10)
                        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                    }
                }

                VStack(alignment: .leading, spacing: 8) {
                    HStack {
                        Text("Local model servers (127.0.0.1)")
                            .font(.headline)
                        Spacer()
                        Button("Re-check") {
                            Task { await runDiscovery() }
                        }
                        .buttonStyle(.borderless)
                        .controlSize(.small)
                    }
                    if localEndpoints.isEmpty {
                        Text("No verified OpenAI-compatible or Ollama server detected on 127.0.0.1:11434 or 127.0.0.1:8000.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    } else {
                        ForEach(localEndpoints) { endpoint in
                            HStack(spacing: 12) {
                                Image(systemName: selectedBackend == .localModel && selectedLocalEndpoint == endpoint ? "checkmark.circle.fill" : "circle")
                                    .foregroundStyle(selectedBackend == .localModel && selectedLocalEndpoint == endpoint ? Color.accentColor : Color.secondary)
                                VStack(alignment: .leading, spacing: 2) {
                                    Text("\(endpoint.serviceKind) · :\(endpoint.port)")
                                        .font(.subheadline.weight(.medium))
                                    Text("\(endpoint.baseURL) · Default: \(endpoint.defaultModel) (\(endpoint.modelCount) model\(endpoint.modelCount == 1 ? "" : "s"))")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button(selectedBackend == .localModel && selectedLocalEndpoint == endpoint ? "Selected" : "Use Local") {
                                    selectedBackend = .localModel
                                    selectedLocalEndpoint = endpoint
                                }
                                .buttonStyle(.bordered)
                                .controlSize(.small)
                            }
                            .padding(10)
                            .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
                        }
                    }
                }
            }
        }
    }

    // MARK: - Step 2: Conservative Starter Presets & Explicit Per-Item Opt-Ins

    private var step2StarterPreset: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Choose a safe starter preset")
                    .font(.title2.weight(.semibold))
                Text("Every preset keeps Remote Control OFF, Act on my behalf OFF, CLI permission bypasses OFF, Privacy Gate set to Enforce, and personal-data sources OFF unless you explicitly opt in below.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            ForEach(MacOnboardingPreset.allCases) { preset in
                Button {
                    selectedPreset = preset
                } label: {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: preset.systemImage)
                            .font(.title3)
                            .foregroundStyle(selectedPreset == preset ? Color.accentColor : Color.secondary)
                            .frame(width: 28)
                        VStack(alignment: .leading, spacing: 3) {
                            HStack {
                                Text(preset.title).font(.headline).foregroundStyle(.primary)
                                Spacer()
                                if selectedPreset == preset {
                                    Image(systemName: "checkmark.circle.fill").foregroundStyle(Color.accentColor)
                                }
                            }
                            Text(preset.subtitle)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.leading)
                        }
                    }
                    .padding(12)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(
                        selectedPreset == preset ? Color.accentColor.opacity(0.12) : Color.secondary.opacity(0.08),
                        in: RoundedRectangle(cornerRadius: 10)
                    )
                    .overlay(
                        RoundedRectangle(cornerRadius: 10)
                            .stroke(selectedPreset == preset ? Color.accentColor : Color.clear, lineWidth: 1.5)
                    )
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("onboarding.preset.\(preset.rawValue)")
            }

            if selectedPreset == .codingHarness || selectedPreset == .both {
                VStack(alignment: .leading, spacing: 8) {
                    HStack(alignment: .top, spacing: 8) {
                        Image(systemName: "shield.lefthalf.filled").foregroundStyle(.green)
                        Text("Verified Seatbelt Workspace Write (optional)")
                            .font(.subheadline.weight(.semibold))
                    }
                    Toggle("Enable Seatbelt Workspace Write for a project folder", isOn: $optIns.enableWorkspaceWriteSandbox)
                        .font(.callout)
                        .accessibilityIdentifier("onboarding.sandboxToggle")
                    if optIns.enableWorkspaceWriteSandbox {
                        HStack(spacing: 8) {
                            TextField("/path/to/your/project", text: $optIns.workspaceWriteProjectPath)
                                .textFieldStyle(.roundedBorder)
                                .font(.caption.monospaced())
                            Button("Choose…") {
                                let panel = NSOpenPanel()
                                panel.canChooseDirectories = true
                                panel.canChooseFiles = false
                                panel.allowsMultipleSelection = false
                                if panel.runModal() == .OK, let url = panel.url {
                                    optIns.workspaceWriteProjectPath = url.path
                                }
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                        Text("Must be a dedicated project subfolder (broad directories like ~ or / are rejected). Global fallback stays Off.")
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                    } else {
                        Text("Global fallback stays Off so Xcode, simulators, and SSH workflows work normally; you can enable Workspace Write per tab or per project anytime under Settings › Privacy & Safety.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .padding(12)
                .background(.green.opacity(0.08), in: RoundedRectangle(cornerRadius: 10))
            }

            if selectedPreset == .personalAssistant || selectedPreset == .both {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Optional personal-data sources (all OFF by default)")
                        .font(.subheadline.weight(.semibold))
                    Toggle("Enable Memory Vault (local Markdown notes)", isOn: $optIns.memoryVault)
                    Toggle("Allow Spotlight document search as context", isOn: $optIns.spotlightDocuments)
                    Toggle("Share Calendar (next 48h) as context", isOn: $optIns.calendarContext)
                    Toggle("Share this Mac's location for local/weather answers", isOn: $optIns.macLocation)
                }
                .font(.callout)
                .padding(12)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            }

            if selectedPreset == .both {
                VStack(alignment: .leading, spacing: 6) {
                    Text("Optional Mac integrations (require explicit confirmation)")
                        .font(.subheadline.weight(.semibold))
                    Toggle("Install ~/.local/bin/cantrip CLI symlink (symlink only)", isOn: $optIns.installCLISymlink)
                    if optIns.installCLISymlink {
                        Toggle("Also add ~/.local/bin to PATH in ~/.zshrc", isOn: $optIns.updateShellRC)
                            .padding(.leading, 18)
                    }
                    Toggle("Enable Background Engine (keep agents running when Cantrip quits)", isOn: $optIns.enableBackgroundEngine)
                }
                .font(.callout)
                .padding(12)
                .background(.quaternary.opacity(0.3), in: RoundedRectangle(cornerRadius: 10))
            }

            if let step2Error {
                HStack(alignment: .top, spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(step2Error)
                        .font(.caption)
                        .foregroundStyle(.primary)
                }
                .padding(10)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                .accessibilityIdentifier("onboarding.step2Error")
            }
        }
    }

    // MARK: - Step 3: Optional Two-Stage Ephemeral QR Pairing

    private var step3OptionalPairing: some View {
        VStack(alignment: .leading, spacing: 14) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Pair iPhone or Apple Watch (Optional)")
                    .font(.title2.weight(.semibold))
                Text("Remote Control is OFF by default. Skip this step to start chatting on your Mac immediately, or enable the encrypted local-network listener with a 5-minute single-use QR ticket.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            switch pairing.stage {
            case .off:
                VStack(alignment: .leading, spacing: 10) {
                    HStack(spacing: 8) {
                        Image(systemName: "lock.shield.fill")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text("Remote Control is OFF — the local-network (LAN/Bonjour) listener is not running.")
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                    }
                    HStack(spacing: 10) {
                        Button {
                            pairing.beginPairIntent()
                        } label: {
                            Label("Pair iPhone / Watch", systemImage: "qrcode")
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("onboarding.pairStart")
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

            case .confirmingListener:
                VStack(alignment: .leading, spacing: 10) {
                    Label("Stage 1: Confirm enabling the local-network listener", systemImage: "antenna.radiowaves.left.and.right")
                        .font(.headline)
                    Text("Enabling Remote Control starts Cantrip's encrypted TLS-PSK LAN/Bonjour listener on this Mac. Paired devices authenticate using a 5-minute single-use pairing ticket (never embedding your long-lived bearer token in the QR).")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                    HStack(spacing: 10) {
                        Button("Enable Local Listener & Show QR") {
                            Task { await enableListenerAndMintQR() }
                        }
                        .buttonStyle(.borderedProminent)
                        .accessibilityIdentifier("onboarding.pairConfirm")
                        Button("Cancel") {
                            pairing.cancelPairIntent()
                        }
                        .buttonStyle(.bordered)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

            case .enablingListener:
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text("Starting encrypted local-network listener and verifying readiness…")
                        .font(.subheadline)
                        .foregroundStyle(.primary)
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))

            case .showingQR(let link, _, let listenerBanner, let activeTickets):
                VStack(alignment: .leading, spacing: 12) {
                    HStack(spacing: 8) {
                        Image(systemName: "dot.radiowaves.left.and.right")
                            .foregroundStyle(.green)
                            .accessibilityHidden(true)
                        Text(listenerBanner)
                            .font(.subheadline.weight(.semibold))
                            .foregroundStyle(.primary)
                    }
                    .padding(10)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(.quaternary.opacity(0.45), in: RoundedRectangle(cornerRadius: 8))
                    .accessibilityIdentifier("onboarding.lanActiveBanner")

                    if let qrImage = Self.makeQRImage(from: link) {
                        HStack {
                            Spacer()
                            Image(nsImage: qrImage)
                                .interpolation(.none)
                                .resizable()
                                .frame(width: 190, height: 190)
                                .padding(10)
                                .background(Color.white, in: RoundedRectangle(cornerRadius: 12))
                            Spacer()
                        }
                    }

                    Text("5-minute single-use pairing ticket (\(activeTickets) active). Never embeds your long-lived bearer token.")
                        .font(.caption)
                        .foregroundStyle(.secondary)

                    HStack(spacing: 10) {
                        Button("Revoke Pending QR Codes") {
                            pairing.revokePendingTickets()
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("onboarding.revokeQR")

                        Button("Rotate Pairing Token", role: .destructive) {
                            pairing.rotateToken { settings.regenerateRemoteControlToken() }
                        }
                        .buttonStyle(.bordered)
                        .accessibilityIdentifier("onboarding.rotateToken")

                        Button("Turn Off Remote Control") {
                            _ = PairingTicketStore.shared.revokeAll()
                            settings.remoteControlEnabled = false
                            pairing.cancelPairIntent()
                        }
                        .buttonStyle(.borderless)
                    }
                }
                .padding(14)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 10))
            }

            if let msg = pairing.statusMessage {
                Text(msg).font(.caption).foregroundStyle(.secondary)
            }
            if let err = pairing.errorMessage {
                HStack(alignment: .top, spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .accessibilityHidden(true)
                    Text(err).font(.caption).foregroundStyle(.primary)
                }
            }
        }
    }

    // MARK: - Actions

    @MainActor
    private func runDiscovery() async {
        isScanning = true
        defer { isScanning = false }
        let cached: [String: BackendStatus.State] = Dictionary(
            uniqueKeysWithValues: BackendStatusMonitor.shared.statuses.map { ($0.id, $0.state) }
        )
        let detectedCLIs = MacOnboardingDiscovery.detectCLIs(cachedStatuses: cached)
        let detectedLocal = await MacOnboardingLocalProbe.probeDefaultEndpoints()
        clis = detectedCLIs
        localEndpoints = detectedLocal
        if let rec = MacOnboardingDiscovery.recommendedBackend(clis: detectedCLIs, localEndpoints: detectedLocal) {
            selectedBackend = rec
            if rec == .localModel { selectedLocalEndpoint = detectedLocal.first }
        }
    }

    @MainActor
    private func applyStep2Preset() -> Bool {
        step2Error = nil
        let plan: MacOnboardingPresetPlan
        do {
            plan = try MacOnboardingPresetPlan.validateAndBuild(
                preset: selectedPreset,
                backend: selectedBackend,
                localEndpoint: selectedLocalEndpoint,
                optIns: optIns
            )
            try plan.apply(to: settings)
        } catch {
            step2Error = error.localizedDescription
            return false
        }
        var notes: [String] = ["Applied \(selectedPreset.title) preset safely."]
        if plan.installCLISymlink {
            do {
                let msg = try CantripInstall.installCommandLineTool(updateShellRC: plan.updateShellRC)
                notes.append(msg)
            } catch {
                notes.append("CLI symlink skipped: \(error.localizedDescription)")
            }
        }
        if plan.enableBackgroundEngine {
            BackgroundEngine.setEnabled(true)
            notes.append("Background Engine enabled.")
        }
        actionBanner = notes.joined(separator: " ")
        return true
    }

    @MainActor
    private func enableListenerAndMintQR() async {
        let port = settings.remoteControlPort
        await pairing.confirmEnableListenerAndMintTicket(
            tokenProvider: { settings.ensureRemoteControlToken() },
            enableRemoteControl: { settings.remoteControlEnabled = true },
            disableRemoteControl: { settings.remoteControlEnabled = false },
            waitForListenerReady: {
                // HostServices debounces server start by 250ms; poll up to 3s for real NWListener .ready
                // (never mistaking static Tailscale serve config for a bound loopback HTTP port).
                let deadline = Date().addingTimeInterval(3.0)
                while Date() < deadline {
                    let url = Tailscale.serveURL(forPort: port)
                    let lan = settings.remoteLANStatus
                    let httpReady = RemoteControlServer.activeServer?.readyHTTPPort == port
                        && settings.remoteControlError == nil
                    let direct = lan.flatMap { status in
                        RemoteLANAddresses.ipv4().first.map { "\($0):\(status.port)" }
                    }
                    let desc = RemoteLANStatusText.describe(
                        lan,
                        pinnedPort: settings.remoteLANPort,
                        addresses: RemoteLANAddresses.ipv4()
                    )
                    let readiness = MacOnboardingListenerReadiness(
                        lanReady: lan != nil,
                        httpListenerReady: httpReady,
                        lanStatus: desc,
                        tailscaleURL: url,
                        direct: direct
                    )
                    if readiness.hasReachableReadyListener {
                        return readiness
                    }
                    try? await Task.sleep(nanoseconds: 100_000_000) // check:allow-timer: bounded 3s readiness poll across HostServices 250ms listener debounce
                }
                return MacOnboardingListenerReadiness(
                    lanReady: false,
                    httpListenerReady: false,
                    lanStatus: "",
                    tailscaleURL: nil,
                    direct: nil
                )
            },
            pairDirectProvider: { issued in
                guard settings.remoteLANStatus != nil,
                      let ip = RemoteLANAddresses.ipv4().first,
                      let pairPort = RemoteControlServer.activeServer?.startPairExchangeLANListener(for: issued) else {
                    return nil
                }
                return "\(ip):\(pairPort)"
            }
        )
    }

    private static func makeQRImage(from text: String) -> NSImage? {
        let filter = CIFilter.qrCodeGenerator()
        filter.message = Data(text.utf8)
        filter.correctionLevel = "M"
        guard let output = filter.outputImage else { return nil }
        let scaled = output.transformed(by: CGAffineTransform(scaleX: 8, y: 8))
        let rep = NSCIImageRep(ciImage: scaled)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }
}
