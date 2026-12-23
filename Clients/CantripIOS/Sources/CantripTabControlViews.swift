import SwiftUI

/// Persistent header state pill for Live Tab Steering & Clean Pause (shared by iOS/Duo, Familiar,
/// and the Mac's Home window). `Paused` persists; `Steered` persists only until the running turn
/// acknowledges the injected note. Uses icon + text (never color alone).
struct CantripTabStatePill: View {
    let session: CantripRemoteSession

    var body: some View {
        if session.tabPaused == true {
            HStack(spacing: 4) {
                Image(systemName: "pause.circle.fill")
                    .font(.caption2.weight(.semibold))
                Text("Paused")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(CantripChildTabStyle.work)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(CantripChildTabStyle.work.opacity(0.16), in: Capsule())
            .accessibilityLabel(session.tabPausedReason.map { "Tab paused: \($0)" } ?? "Tab paused")
            .accessibilityIdentifier("tab.state.paused")
        } else if session.isStreaming, let note = session.steeredNote, !note.isEmpty {
            HStack(spacing: 4) {
                Image(systemName: "arrow.triangle.turn.up.right.circle.fill")
                    .font(.caption2.weight(.semibold))
                Text("Steered")
                    .font(.caption2.weight(.semibold))
                    .lineLimit(1)
            }
            .foregroundStyle(Color.accentColor)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.accentColor.opacity(0.16), in: Capsule())
            .accessibilityLabel("Tab steered: \(note)")
            .accessibilityIdentifier("tab.state.steered")
        }
    }
}

/// Compact, read-only strip placed in the notice band above the transcript when a tab is passively
/// waiting on a registered `cantrip schedule wait` (Stop remains exclusively in Tasks → Upcoming).
struct CantripTabWaitingBanner: View {
    let session: CantripRemoteSession
    var compact: Bool = false

    var body: some View {
        if session.isWaitingOnWait, let summary = session.activeWaitSummary() {
            HStack(spacing: 6) {
                Image(systemName: "hourglass")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.waitingIndigo)
                    .accessibilityHidden(true)
                Text(summary)
                    .font(.caption.weight(.medium))
                    .foregroundStyle(.primary)
                    .lineLimit(compact ? 1 : 2)
                    .truncationMode(.tail)
                Spacer(minLength: 0)
            }
            .padding(.horizontal, 10)
            .padding(.vertical, compact ? 5 : 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(CantripHomeTheme.waitingIndigo.opacity(0.11), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(CantripHomeTheme.waitingIndigo.opacity(0.24), lineWidth: 1)
            )
            .accessibilityElement(children: .combine)
            .accessibilityLabel(
                [summary, session.primaryActiveWaitDetail].compactMap { $0 }.joined(separator: ". ")
            )
            .accessibilityIdentifier("tab.waiting.banner")
        }
    }
}

/// Contextual Live Steering / Clean Pause / Resume control following UI Critic HIG:
/// - Compact / folded Duo (`compact: true`): single contextual button (`Resume` when paused;
///   menu with `Steer…` + `Clean Pause` when running).
/// - Unfolded Duo / macOS (`compact: false`): explicit `Steer` + `Pause` (or `Resume`) toolbar controls.
struct CantripTabRunControls: View {
    @ObservedObject var remote: CantripRemoteModel
    let session: CantripRemoteSession
    var compact: Bool = false

    @State private var showingSteerSheet = false
    @State private var confirmingPause = false
    @State private var isBusy = false

    private var supportsSteer: Bool { session.supportsTabSteering == true }
    private var supportsPause: Bool { session.supportsCleanPause == true }
    private var isPaused: Bool { session.tabPaused == true }
    private var disabled: Bool { !remote.isConnected || remote.isMutating || isBusy }

    var body: some View {
        Group {
            if isPaused && supportsPause {
                Button {
                    Task {
                        isBusy = true
                        await remote.resumePausedSession(sessionID: session.id)
                        isBusy = false
                    }
                } label: {
                    HStack(spacing: 4) {
                        if isBusy { ProgressView().controlSize(.small) }
                        else { Image(systemName: "play.fill").font(.caption.weight(.semibold)) }
                        Text("Resume")
                            .font(.caption.weight(.semibold))
                            .lineLimit(1)
                    }
                    .frame(minHeight: compact ? 36 : 28)
                }
                .buttonStyle(.borderedProminent)
                .tint(CantripChildTabStyle.work)
                .disabled(disabled)
                .accessibilityLabel("Resume paused tab")
                .accessibilityIdentifier("tab.control.resume")
            } else if session.isStreaming && (supportsSteer || supportsPause) {
                if compact {
                    Menu {
                        if supportsSteer {
                            Button {
                                showingSteerSheet = true
                            } label: {
                                Label("Steer…", systemImage: "arrow.triangle.turn.up.right.circle")
                            }
                        }
                        if supportsPause {
                            Button {
                                confirmingPause = true
                            } label: {
                                Label("Clean Pause", systemImage: "pause.circle")
                            }
                        }
                    } label: {
                        Image(systemName: "slider.horizontal.3")
                            .font(.callout.weight(.semibold))
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .disabled(disabled)
                    .accessibilityLabel("Run controls: Steer or Clean Pause")
                    .accessibilityIdentifier("tab.control.menu")
                } else {
                    HStack(spacing: 6) {
                        if supportsSteer {
                            Button {
                                showingSteerSheet = true
                            } label: {
                                Label("Steer", systemImage: "arrow.triangle.turn.up.right.circle")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .disabled(disabled)
                            .help("Inject a steering note at the next tool boundary without losing WIP")
                            .accessibilityIdentifier("tab.control.steer")
                        }
                        if supportsPause {
                            Button {
                                confirmingPause = true
                            } label: {
                                Label("Pause", systemImage: "pause.circle")
                                    .font(.caption.weight(.semibold))
                            }
                            .buttonStyle(.bordered)
                            .disabled(disabled)
                            .help("Checkpoint current work and pause queued work")
                            .accessibilityIdentifier("tab.control.pause")
                        }
                    }
                }
            }
        }
        .sheet(isPresented: $showingSteerSheet) {
            CantripTabSteerSheet(tabTitle: session.title) { note in
                await remote.steerSession(sessionID: session.id, message: note)
            }
        }
        .confirmationDialog(
            "Clean Pause “\(session.title)”?",
            isPresented: $confirmingPause,
            titleVisibility: .visible
        ) {
            Button("Clean Pause") {
                Task {
                    isBusy = true
                    await remote.cleanPauseSession(sessionID: session.id)
                    isBusy = false
                }
            }
            Button("Cancel", role: .cancel) {}
        } message: {
            Text("Checkpoint current work and pause queued work.")
        }
    }
}

/// Focused sheet/popover for injecting a mid-turn steering note without cluttering the composer.
struct CantripTabSteerSheet: View {
    let tabTitle: String
    let onInject: (String) async -> Bool
    @Environment(\.dismiss) private var dismiss
    @State private var note = ""
    @State private var isSending = false

    private var trimmed: String { note.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 12) {
                Text("Injects a non-destructive steering note into “\(tabTitle)” at its next tool boundary without discarding progress.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                TextEditor(text: $note)
                    .font(.body)
                    .frame(minHeight: 120)
                    .padding(8)
                    .background(Color(.secondarySystemBackground), in: RoundedRectangle(cornerRadius: 10))
                    .accessibilityLabel("Steering note")
                    .accessibilityIdentifier("tab.steer.input")
                Spacer(minLength: 0)
            }
            .padding()
            .navigationTitle("Steer Tab")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                        .disabled(isSending)
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button {
                        isSending = true
                        Task {
                            let ok = await onInject(trimmed)
                            isSending = false
                            if ok { dismiss() }
                        }
                    } label: {
                        if isSending { ProgressView().controlSize(.small) }
                        else { Text("Inject") }
                    }
                    .disabled(trimmed.isEmpty || isSending)
                    .accessibilityIdentifier("tab.steer.inject")
                }
            }
        }
        #if os(macOS)
        .frame(minWidth: 420, minHeight: 260)
        #endif
    }
}
