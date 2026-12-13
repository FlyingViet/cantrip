import SwiftUI

extension EnvironmentValues {
    /// Minimal bottom hardware clearance (home-indicator clearance <= 14 pt when keyboard is hidden;
    /// 0 when keyboard is shown or on non-Duo devices) propagated into Duo shell columns so bottom
    /// controls stay tightly anchored and aligned near the bottom edge without double-padding.
    @Entry var cantripDuoBottomSafeInset: CGFloat = 0
    /// Height of the active software keyboard overlapping a keyboard-ignoring Duo sidebar so its
    /// `ScrollView` can still scroll bottom tabs cleanly above the keyboard without shifting layout.
    @Entry var cantripDuoSidebarKeyboardOverlap: CGFloat = 0
}

/// Unified compact sidebar/drawer footer combining a clickable multi-server selector (friendly host
/// name + connection status dot + server switcher/details popover) with the Local model button.
struct CantripServerSelectorFooter: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject private var servers: ServerProfiles
    /// Highlights the Local button when Direct Local (macOS) or a Private Local tab (iOS) is active.
    let isLocalActive: Bool
    /// Runs when the user clicks the Local pill.
    let onSelectLocal: () -> Void
    /// Opens Settings (Macs page) to manage paired hosts.
    let onManageHosts: () -> Void
    /// Optional trailing Settings icon button (iPhone/iPad drawers without a separate Settings button).
    var onOpenSettings: (() -> Void)? = nil
    /// Accessibility identifier prefix (`"sidebar."` on macOS, `"duo.sidebar."` or `"drawer."` on iOS).
    var idPrefix: String = "sidebar."
    /// Optional tooltip override for the Local button.
    var localHelp: String = "Switch to Local model"

    @State private var showingServerPopover = false
    @State private var showingPairSheet = false
    @State private var switchingServerID: UUID?
    @State private var switchError: String?
    @Environment(\.cantripDuoBottomSafeInset) private var duoBottomSafeInset

    /// Renders the server selector menu content directly (shared by the interactive popover and UI verification).
    var serverMenuContent: some View {
        CantripServerSelectorMenuCard(
            remote: remote,
            servers: servers,
            displayName: displayName,
            endpointDetail: endpointDetail,
            statusColor: statusColor,
            switchingServerID: nil,
            onSelect: { _ in },
            onPairMac: {},
            onManageHosts: onManageHosts
        )
    }

    init(
        remote: CantripRemoteModel,
        isLocalActive: Bool,
        onSelectLocal: @escaping () -> Void,
        onManageHosts: @escaping () -> Void,
        onOpenSettings: (() -> Void)? = nil,
        idPrefix: String = "sidebar.",
        localHelp: String = "Switch to Local model",
        initialPopoverOpen: Bool = false
    ) {
        self.remote = remote
        _servers = ObservedObject(wrappedValue: remote.servers)
        self.isLocalActive = isLocalActive
        self.onSelectLocal = onSelectLocal
        self.onManageHosts = onManageHosts
        self.onOpenSettings = onOpenSettings
        self.idPrefix = idPrefix
        self.localHelp = localHelp
        _showingServerPopover = State(initialValue: initialPopoverOpen)
    }

    private var selectedServer: SavedServer? { servers.selected }
    private var isSelectedLocal: Bool {
        selectedServer != nil && selectedServer?.id == remote.localServerID
    }
    private var displayName: String {
        CantripServerDisplay.friendlyName(
            for: selectedServer,
            isLocal: isSelectedLocal,
            fallbackHost: remote.endpointHost
        )
    }
    private var endpointDetail: String {
        CantripServerDisplay.endpointDetail(
            for: selectedServer,
            isLocal: isSelectedLocal,
            activeEndpoint: remote.endpointHost,
            routeLabel: remote.routeLabel,
            isSelected: true
        )
    }
    private var statusColor: Color {
        switch remote.connectionState {
        case .connected: CantripHomeTheme.connectedGreen
        case .reconnecting: CantripHomeTheme.workingAmber
        case .disconnected: CantripHomeTheme.idleDot
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let error = remote.errorMessage ?? switchError {
                Label(error, systemImage: "exclamationmark.triangle")
                    .font(.caption2)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
                    .accessibilityIdentifier("cantrip-tab-error")
            }
            HStack(spacing: 6) {
                serverButton
                localButton
                if let onOpenSettings {
                    Button(action: onOpenSettings) {
                        Image(systemName: "gearshape")
                            .font(.system(size: 15, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                            .overlay(
                                RoundedRectangle(cornerRadius: 8, style: .continuous)
                                    .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
                            )
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel("Settings")
                    .accessibilityIdentifier("\(idPrefix)settings")
                }
            }
        }
        .padding(.horizontal, 12)
        .padding(.top, 9)
        .padding(.bottom, max(10, duoBottomSafeInset))
        .overlay(alignment: .top) {
            Rectangle()
                .fill(CantripHomeTheme.hairline)
                .frame(height: 1)
        }
        .sheet(isPresented: $showingPairSheet) {
            SettingsPairMacSheet(remote: remote)
        }
        .task(id: "\(servers.selectedID?.uuidString ?? "")-\(servers.servers.count)") {
            await remote.refreshServerReachability(force: false)
        }
    }

    private var serverButton: some View {
        Button {
            servers.refreshCredentialStatus()
            showingServerPopover.toggle()
        } label: {
            HStack(spacing: 7) {
                Circle()
                    .fill(statusColor)
                    .frame(width: 7, height: 7)
                    .shadow(color: remote.isConnected ? CantripHomeTheme.connectedGreen.opacity(0.55) : .clear, radius: 4)
                Text(displayName)
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(Color.primary.opacity(0.88))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 2)
                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 9)
            .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
            .background(CantripHomeTheme.cardFill, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(CantripHomeTheme.cardBorder, lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help("\(displayName) · \(endpointDetail)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Cantrip server: \(displayName)")
        .accessibilityValue("\(remote.connectionLabel), \(endpointDetail)")
        .accessibilityHint("Shows server connection details and switches between paired Macs")
        .accessibilityIdentifier("\(idPrefix)serverSelector")
        #if os(iOS)
        // On iOS, `arrowEdge: .bottom` places the arrow on the popover's bottom edge so the menu
        // opens UPWARD above the sidebar footer instead of clipping off the bottom of the screen.
        .popover(isPresented: $showingServerPopover, attachmentAnchor: .rect(.bounds), arrowEdge: .bottom) {
            serverPopover
                .presentationCompactAdaptation(.popover)
        }
        #else
        .popover(isPresented: $showingServerPopover, arrowEdge: .top) {
            serverPopover
        }
        #endif
    }

    private var localButton: some View {
        Button(action: onSelectLocal) {
            HStack(spacing: 5) {
                Image(systemName: "laptopcomputer")
                    .font(.system(size: 11.5, weight: .medium))
                Text("Local")
                    .font(.system(size: 12, weight: .medium))
                    .lineLimit(1)
            }
            .foregroundStyle(isLocalActive ? CantripHomeTheme.accentSky : Color.primary.opacity(0.75))
            .padding(.horizontal, 9)
            .frame(minHeight: 32)
            .background(
                isLocalActive ? CantripHomeTheme.accentBlue.opacity(0.18) : CantripHomeTheme.cardFill,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(
                        isLocalActive ? CantripHomeTheme.accentSky.opacity(0.35) : CantripHomeTheme.cardBorder,
                        lineWidth: 1
                    )
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .help(localHelp)
        .accessibilityLabel("Local")
        .accessibilityAddTraits(isLocalActive ? .isSelected : [])
        .accessibilityIdentifier("\(idPrefix)directLocal")
    }

    private var serverPopover: some View {
        CantripServerSelectorMenuCard(
            remote: remote,
            servers: servers,
            displayName: displayName,
            endpointDetail: endpointDetail,
            statusColor: statusColor,
            switchingServerID: switchingServerID,
            onSelect: { server in
                let isSelected = server.id == servers.selectedID
                let missing = servers.missingCredentialIDs.contains(server.id)
                guard !isSelected, !missing, switchingServerID == nil else {
                    if missing {
                        showingServerPopover = false
                        onManageHosts()
                    }
                    return
                }
                switchingServerID = server.id
                switchError = nil
                // Dismiss the popover before switching so closing the drawer on server change
                // never leaves a detached popover hovering over the reconnecting screen.
                showingServerPopover = false
                Task {
                    defer { switchingServerID = nil }
                    do {
                        try await remote.selectServer(server)
                    } catch {
                        switchError = error.localizedDescription
                    }
                }
            },
            onPairMac: {
                showingServerPopover = false
                showingPairSheet = true
            },
            onManageHosts: {
                showingServerPopover = false
                onManageHosts()
            }
        )
    }
}

/// Pure view body for the multi-server selector popover (no `@State`, reusable in tests and previews).
private struct CantripServerSelectorMenuCard: View {
    @ObservedObject var remote: CantripRemoteModel
    @ObservedObject var servers: ServerProfiles
    let displayName: String
    let endpointDetail: String
    let statusColor: Color
    let switchingServerID: UUID?
    let onSelect: (SavedServer) -> Void
    let onPairMac: () -> Void
    let onManageHosts: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            VStack(alignment: .leading, spacing: 3) {
                HStack(spacing: 6) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 8, height: 8)
                    Text(displayName)
                        .font(.subheadline.weight(.semibold))
                    Spacer(minLength: 6)
                    Text(remote.connectionLabel)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(remote.isConnected ? CantripHomeTheme.connectedGreen : .secondary)
                }
                Text(endpointDetail)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .textSelection(.enabled)
                    .lineLimit(2)
            }

            Divider()

            VStack(alignment: .leading, spacing: 4) {
                Text("SERVERS")
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 4)

                if servers.servers.isEmpty {
                    Text("No paired servers yet.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 4)
                        .padding(.vertical, 4)
                } else if servers.servers.count > 4 {
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(servers.servers) { server in
                                serverRow(server)
                            }
                        }
                    }
                    .frame(maxHeight: 200)
                } else {
                    ForEach(servers.servers) { server in
                        serverRow(server)
                    }
                }
            }

            Divider()

            VStack(spacing: 2) {
                Button(action: onPairMac) {
                    Label("Pair a Mac…", systemImage: "plus.circle")
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("serverSelector.pairMac")

                Button(action: onManageHosts) {
                    Label("Manage Hosts…", systemImage: "slider.horizontal.3")
                        .font(.callout)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 6)
                        .padding(.vertical, 6)
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityIdentifier("serverSelector.manageHosts")
            }
        }
        .padding(12)
        .frame(minWidth: 268, maxWidth: 320)
        .task {
            await remote.refreshServerReachability(force: true)
        }
        #if os(iOS)
        .fixedSize(horizontal: false, vertical: true)
        .presentationBackground(CantripHomeTheme.elevatedSurface)
        #endif
    }

    private func dotColor(for state: CantripServerDotState) -> Color {
        switch state {
        case .online: CantripHomeTheme.connectedGreen
        case .reconnecting: CantripHomeTheme.workingAmber
        case .missingCredential: .orange
        case .offline: CantripHomeTheme.idleDot
        }
    }

    private func serverRow(_ server: SavedServer) -> some View {
        let isSelected = server.id == servers.selectedID
        let isLocal = server.id == remote.localServerID
        let missing = servers.missingCredentialIDs.contains(server.id)
        let dotState = remote.dotState(for: server)
        let title = CantripServerDisplay.friendlyName(for: server, isLocal: isLocal)
        let detail = CantripServerDisplay.endpointDetail(
            for: server,
            isLocal: isLocal,
            activeEndpoint: remote.endpointHost,
            routeLabel: remote.routeLabel,
            isSelected: isSelected
        )

        return Button { onSelect(server) } label: {
            HStack(spacing: 8) {
                Circle()
                    .fill(dotColor(for: dotState))
                    .frame(width: 7, height: 7)
                VStack(alignment: .leading, spacing: 1) {
                    HStack(spacing: 5) {
                        Text(title)
                            .font(.callout.weight(isSelected ? .semibold : .regular))
                            .foregroundStyle(.primary)
                            .lineLimit(1)
                        if isLocal {
                            Text("This Mac")
                                .font(.caption2.weight(.medium))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1)
                                .background(Color.white.opacity(0.08), in: Capsule())
                        }
                    }
                    Text(missing ? "Pairing token required" : detail)
                        .font(.caption2)
                        .foregroundStyle(missing ? .orange : .secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
                Spacer(minLength: 6)
                if switchingServerID == server.id {
                    ProgressView().controlSize(.mini)
                } else if isSelected {
                    Image(systemName: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(CantripHomeTheme.accentSky)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                isSelected ? CantripHomeTheme.activeTileFill : Color.clear,
                in: RoundedRectangle(cornerRadius: 8, style: .continuous)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityValue(remote.serverStatusAccessibilityValue(for: server))
        .accessibilityIdentifier("serverSelector.server.\(title)")
    }
}
