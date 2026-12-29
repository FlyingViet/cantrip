import SwiftUI
import ApplicationServices

struct MacAccessView: View {
    @ObservedObject private var desktop = RemoteDesktop.shared
    @ObservedObject private var attention = MacAttention.shared
    @ObservedObject private var windows = AgentWindows.shared
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Toggle(isOn: $desktop.enabled) {
                Text("Allow paired clients to view and control this Mac").fixedSize(horizontal: false, vertical: true)
            }
            Text("View Mac is off by default. Enabling it allows any client with your pairing token to start a five-minute session. Screen Recording and Accessibility must be granted here first. Screen frames and typed text are not saved or sent to AI models.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if desktop.activeUntil != nil {
                Label("Remote viewing is active", systemImage: "display")
                Button("End Remote View Now", role: .destructive) { desktop.stop() }
            }

            Toggle(isOn: Binding(get: { windows.enabled }, set: { windows.setEnabled($0) })) {
                Text("Let agents use Mac apps in background windows").fixedSize(horizontal: false, vertical: true)
            }
            Text("Off by default. Agents work behind your own windows, without your pointer or keyboard. Opening an app asks you, and so does each action that does more than move around. What a window shows goes to the agent's AI model.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if !windows.windows.isEmpty {
                Button("Stop \(AgentWindows.countLabel(windows.windows.count))", role: .destructive) { windows.stopAll() }
            }

            FlowLayout(spacing: 8, lineSpacing: 4) {
                Button("Screen Recording Settings") { open(.screenRecording) }
                Button("Accessibility Settings") { open(.accessibility) }
            }
            ForEach(attention.issues) { issue in
                Button(issue.title) { open(issue.permission) }
            }
            if let error { Text(error).foregroundStyle(.orange) }
            Text("Protected dialogs may not accept remote input or appear in captures. Touch ID and macOS authorization are never replaced by phone approval.")
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
    }

    private func open(_ permission: MacPermission) {
        if permission == .screenRecording { ScreenCapture.shared.requestAccess() }
        if permission == .accessibility, !AXIsProcessTrusted() {
            let options = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
            _ = AXIsProcessTrustedWithOptions(options)
        }
        do { try attention.openSettings(permission) }
        catch { self.error = error.localizedDescription }
    }
}

struct MacDesktopStatusView: View {
    @ObservedObject private var desktop = RemoteDesktop.shared
    @ObservedObject private var windows = AgentWindows.shared

    var body: some View {
        if !windows.windows.isEmpty {
            Menu {
                ForEach(windows.windows) { window in
                    Section("\(window.app) · \(window.tab)") {
                        Button("Show \(window.app)") {
                            Task {
                                do { try await windows.show(window.id) }
                                catch { Log.write("agent-windows: couldn't show a window") }
                            }
                        }
                        Button("Stop Using \(window.app)") { try? windows.stop(window.id) }
                    }
                }
                Divider()
                Button("Stop All", role: .destructive) { windows.stopAll() }
            } label: {
                Label(AgentWindows.countLabel(windows.windows.count), systemImage: "macwindow.on.rectangle")
            }
            .fixedSize()
            .help("Agents are using these apps in the background")
        }
        if desktop.activeUntil != nil {
            Button {
                desktop.stop()
            } label: {
                Label("End Remote View", systemImage: "display")
                    .foregroundStyle(.orange)
            }
            .help("A paired client is viewing this Mac. Click to disconnect it immediately.")
        }
    }
}
