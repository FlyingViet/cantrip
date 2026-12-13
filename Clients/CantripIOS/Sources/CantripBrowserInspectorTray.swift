import SwiftUI

/// Bounding-box highlight and floating selector badge drawn over the inspected screenshot.
struct CantripBrowserHighlightOverlay: View {
    let picked: CantripBrowserPickedElement
    let imageSize: CGSize
    let containerSize: CGSize

    var body: some View {
        let rect = CantripBrowserCoordinateMapper.overlayRect(
            for: picked.normalizedRect,
            imageSize: imageSize,
            in: containerSize
        )
        if rect.width > 0, rect.height > 0 {
            let badgeText = overlayTitle
            let placeBelow = rect.minY < 34
            let badgeY = placeBelow
                ? min(containerSize.height - 16, rect.maxY + 14)
                : max(16, rect.minY - 14)
            let badgeX = min(max(rect.midX, 96), max(96, containerSize.width - 96))

            ZStack {
                Rectangle()
                    .fill(CantripHomeTheme.accentSky.opacity(0.18))
                    .overlay(
                        Rectangle()
                            .strokeBorder(CantripHomeTheme.accentSky, lineWidth: 2)
                    )
                    .frame(width: rect.width, height: rect.height)
                    .position(x: rect.midX, y: rect.midY)

                Text(badgeText)
                    .font(.caption2.monospaced().weight(.semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.84), in: Capsule())
                    .overlay(Capsule().strokeBorder(CantripHomeTheme.accentSky.opacity(0.85), lineWidth: 1))
                    .frame(maxWidth: min(280, max(160, containerSize.width - 24)))
                    .position(x: badgeX, y: badgeY)
            }
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }

    private var overlayTitle: String {
        let dims = "\(CantripBrowserContextAttachment.clampedInt(picked.rect.width))×\(CantripBrowserContextAttachment.clampedInt(picked.rect.height))"
        if let testID = picked.testID, !testID.isEmpty {
            return "<\(picked.tagName)> [\(testID)] · \(dims)"
        }
        return "\(picked.selector) · \(dims)"
    }
}

/// Bottom inspector tray inside `CantripBrowserViewer`: picked DOM element details,
/// scrubbed console/network errors list, and one-tap Attach to Prompt CTA.
struct CantripBrowserInspectorTray: View {
    let frame: CantripBrowserFrame?
    let onDemand: Bool
    let ended: Bool
    let picked: CantripBrowserPickedElement?
    let pickError: String?
    let diagnostics: [CantripBrowserDiagnostic]
    let diagnosticsTotal: Int
    @Binding var showDiagnostics: Bool
    @Binding var includeDiagnostics: Bool
    let onClearPick: () -> Void
    let onRefreshDiagnostics: () -> Void
    let onAttach: (() -> Void)?

    @State private var showElementDetails = false

    private var hasAttachableContent: Bool {
        picked != nil || (includeDiagnostics && !diagnostics.isEmpty) || frame != nil
    }

    private var attachTitle: String {
        let diagCount = includeDiagnostics ? diagnostics.count : 0
        if picked != nil && diagCount > 0 {
            return "Attach Element + \(diagCount) \(diagCount == 1 ? "Error" : "Errors")"
        }
        if picked != nil {
            return "Attach Element to Prompt"
        }
        if diagCount > 0 {
            return "Attach \(diagCount) \(diagCount == 1 ? "Error" : "Errors") to Prompt"
        }
        return "Attach Page Context"
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            if let pickError {
                Label(pickError, systemImage: "exclamationmark.triangle")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .lineLimit(2)
            }

            if let picked {
                pickedElementSection(picked)
            }

            if showDiagnostics {
                diagnosticsSection
            }

            HStack(spacing: 8) {
                CantripBrowserModeBadge(
                    live: !ended && (frame?.active == true),
                    inspecting: !ended && onDemand && (frame?.active != true)
                )
                Text(ended ? "Browser session ended" : (frame?.url ?? "Connecting…"))
                    .font(.caption)
                    .lineLimit(1)
                    .truncationMode(.middle)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                if let w = frame?.viewportWidth ?? frame?.width,
                   let h = frame?.viewportHeight ?? frame?.height, w > 0, h > 0 {
                    Text("\(w)×\(h)")
                        .font(.caption2.monospacedDigit())
                        .foregroundStyle(.secondary)
                }
            }

            if let onAttach, hasAttachableContent {
                Button(action: onAttach) {
                    Label(attachTitle, systemImage: "paperclip")
                        .font(.subheadline.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .frame(minHeight: 36)
                }
                .buttonStyle(.borderedProminent)
                .tint(CantripHomeTheme.accentBlue)
                .accessibilityIdentifier("browser.inspector.attach")
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.bar)
    }

    @ViewBuilder
    private func pickedElementSection(_ element: CantripBrowserPickedElement) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 10) {
                if let cropData = element.cropJPEG, let cropImage = UIImage(data: cropData) {
                    Image(uiImage: cropImage)
                        .resizable()
                        .scaledToFill()
                        .frame(width: 48, height: 48)
                        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                        .overlay(
                            RoundedRectangle(cornerRadius: 8, style: .continuous)
                                .strokeBorder(.secondary.opacity(0.35), lineWidth: 1)
                        )
                }
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text(element.selector)
                            .font(.caption.monospaced().weight(.semibold))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                        Spacer(minLength: 4)
                        Button(action: onClearPick) {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                                #if os(iOS)
                                .frame(minWidth: 44, minHeight: 44)
                                #else
                                .frame(minWidth: 28, minHeight: 28)
                                #endif
                                .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Clear selected element")
                    }
                    HStack(spacing: 6) {
                        Text("<\(element.tagName)>")
                            .font(.caption2.monospaced())
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(CantripHomeTheme.accentSky.opacity(0.18), in: Capsule())
                        if let testID = element.testID, !testID.isEmpty {
                            Text("testid:\(testID)")
                                .font(.caption2.monospaced())
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.green.opacity(0.18), in: Capsule())
                        }
                        if let comp = element.componentHint, !comp.isEmpty {
                            Text(comp)
                                .font(.caption2.weight(.semibold))
                                .lineLimit(1)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color.purple.opacity(0.22), in: Capsule())
                        }
                        Text("\(CantripBrowserContextAttachment.clampedInt(element.rect.width))×\(CantripBrowserContextAttachment.clampedInt(element.rect.height))")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                }
            }

            Button {
                withAnimation(.snappy) { showElementDetails.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showElementDetails ? "chevron.down" : "chevron.right")
                        .font(.caption2.weight(.semibold))
                    Text(showElementDetails ? "Hide styles & HTML" : "Show styles (\(element.computedStyles.count)) & HTML")
                        .font(.caption2.weight(.medium))
                }
                .foregroundStyle(.secondary)
                #if os(iOS)
                .frame(minHeight: 36, alignment: .leading)
                #else
                .frame(minHeight: 24, alignment: .leading)
                #endif
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            if showElementDetails {
                ScrollView {
                    VStack(alignment: .leading, spacing: 6) {
                        if !element.computedStyles.isEmpty {
                            let styleText = element.computedStyles
                                .sorted { $0.key < $1.key }
                                .map { "\($0.key): \($0.value)" }
                                .joined(separator: " · ")
                            Text(styleText)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !element.outerHTML.isEmpty {
                            Text(element.outerHTML)
                                .font(.caption2.monospaced())
                                .foregroundStyle(.primary.opacity(0.9))
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(6)
                                .background(Color.black.opacity(0.35), in: RoundedRectangle(cornerRadius: 6))
                        }
                    }
                }
                .frame(maxHeight: 110)
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CantripHomeTheme.accentSky.opacity(0.35), lineWidth: 1)
        )
    }

    private var diagnosticsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Label("Console & Network (\(diagnostics.count))", systemImage: "exclamationmark.triangle")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(diagnostics.isEmpty ? .secondary : .primary)
                if diagnosticsTotal > diagnostics.count {
                    Text("last \(diagnostics.count) of \(diagnosticsTotal)")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Spacer(minLength: 4)
                if !diagnostics.isEmpty {
                    Toggle("Include", isOn: $includeDiagnostics)
                        .labelsHidden()
                        .controlSize(.mini)
                        .accessibilityLabel("Include browser errors in prompt")
                    Text("Include")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Button(action: onRefreshDiagnostics) {
                    Image(systemName: "arrow.clockwise")
                        .font(.caption)
                        #if os(iOS)
                        .frame(minWidth: 44, minHeight: 44)
                        #else
                        .frame(minWidth: 28, minHeight: 28)
                        #endif
                        .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Refresh diagnostics")
            }

            if diagnostics.isEmpty {
                Text("No console errors or failed 4xx/5xx requests captured for this page.")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 5) {
                        ForEach(diagnostics.reversed()) { entry in
                            diagnosticRow(entry)
                        }
                    }
                }
                .frame(maxHeight: 120)
            }
        }
        .padding(8)
        .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.secondary.opacity(0.25), lineWidth: 1)
        )
    }

    private func diagnosticRow(_ entry: CantripBrowserDiagnostic) -> some View {
        let isError = entry.level == "error" || (entry.statusCode ?? 0) >= 500
        let badge: String = {
            if entry.kind == "network", let code = entry.statusCode { return "\(code)" }
            if entry.kind == "network" { return "NET" }
            if entry.kind == "exception" { return "EXC" }
            return entry.level == "warning" ? "WARN" : "ERR"
        }()
        return HStack(alignment: .top, spacing: 6) {
            Text(badge)
                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                .foregroundStyle(isError ? Color.white : Color.black)
                .padding(.horizontal, 5)
                .padding(.vertical, 2)
                .background(isError ? Color.red.opacity(0.88) : CantripHomeTheme.workingAmber, in: Capsule())
            VStack(alignment: .leading, spacing: 1) {
                Text(entry.message)
                    .font(.caption2.monospaced())
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                if let src = entry.source, !src.isEmpty {
                    Text(src)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

struct CantripBrowserModeBadge: View {
    let live: Bool
    var inspecting: Bool = false

    var body: some View {
        HStack(spacing: 4) {
            if live {
                Circle().fill(.red).frame(width: 6, height: 6)
            } else if inspecting {
                Circle().fill(CantripHomeTheme.accentSky).frame(width: 6, height: 6)
            }
            Text(live ? "Live" : inspecting ? "Inspect" : "Agent Chrome")
        }
        .font(.caption2.weight(.semibold))
        .foregroundStyle(.white)
        .padding(.horizontal, 7)
        .padding(.vertical, 2)
        .background(.black.opacity(0.65), in: Capsule())
    }
}

/// Compact inline `Inspect Page` button shown below the latest finished browser-using reply.
struct CantripBrowserInspectPill: View {
    let onInspect: () -> Void

    var body: some View {
        Button(action: onInspect) {
            HStack(spacing: 6) {
                Image(systemName: "viewfinder")
                    .font(.caption.weight(.semibold))
                Text("Inspect Page")
                    .font(.caption.weight(.semibold))
            }
            .foregroundStyle(CantripHomeTheme.accentSky)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .frame(minHeight: 32)
            .background(CantripHomeTheme.accentSky.opacity(0.12), in: Capsule())
            .overlay(Capsule().strokeBorder(CantripHomeTheme.accentSky.opacity(0.35), lineWidth: 1))
            .contentShape(Capsule())
        }
        .buttonStyle(.plain)
        .accessibilityLabel("Inspect Page")
        .accessibilityHint("Reopens Agent Chrome to pick a DOM element and capture console or network errors")
        .accessibilityIdentifier("browser.inspect.inline")
    }
}

/// Structured frontend-inspector context chip shown directly above the composer on iOS/Duo and macOS.
struct CantripBrowserContextChip: View {
    let attachment: CantripBrowserContextAttachment
    var disabled: Bool = false
    var cropDroppedForImageLimit: Bool = false
    let onRemove: () -> Void

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            RoundedRectangle(cornerRadius: 1.5)
                .fill(CantripHomeTheme.accentSky)
                .frame(width: 3)
                .padding(.vertical, 2)

            if let thumb = attachment.cropImage?.preview {
                Image(uiImage: thumb)
                    .resizable()
                    .scaledToFill()
                    .frame(width: 34, height: 34)
                    .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .strokeBorder(.secondary.opacity(0.3), lineWidth: 1)
                    )
            } else {
                Image(systemName: "viewfinder")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(CantripHomeTheme.accentSky)
                    .frame(width: 28, height: 28)
                    .background(CantripHomeTheme.accentSky.opacity(0.14), in: RoundedRectangle(cornerRadius: 6))
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(attachment.headline)
                        .font(.caption.monospaced().weight(.semibold))
                        .foregroundStyle(.primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if !attachment.diagnostics.isEmpty {
                        Text("\(attachment.diagnostics.count) err")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundStyle(.white)
                            .padding(.horizontal, 5)
                            .padding(.vertical, 1)
                            .background(Color.red.opacity(0.88), in: Capsule())
                    }
                }
                HStack(spacing: 6) {
                    Text(attachment.displayHost)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    if let vp = attachment.viewportLabel {
                        Text("· \(vp)")
                            .font(.caption2.monospacedDigit())
                            .foregroundStyle(.secondary)
                    }
                    if let testID = attachment.element?.testID, !testID.isEmpty {
                        Text("· \(testID)")
                            .font(.caption2.monospaced())
                            .foregroundStyle(CantripHomeTheme.accentSky)
                            .lineLimit(1)
                    }
                }
                if cropDroppedForImageLimit {
                    Text("4-image limit reached — text context will send without crop.")
                        .font(.caption2)
                        .foregroundStyle(CantripHomeTheme.workingAmber)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 4)

            Button(action: onRemove) {
                Image(systemName: "xmark.circle.fill")
                    .font(.body)
                    .foregroundStyle(.secondary)
                    #if os(iOS)
                    .frame(minWidth: 44, minHeight: 44)
                    #else
                    .frame(minWidth: 32, minHeight: 32)
                    #endif
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(disabled)
            .accessibilityLabel("Remove browser inspector context")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 7)
        .background(
            Color.secondary.opacity(0.12),
            in: RoundedRectangle(cornerRadius: 10, style: .continuous)
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(CantripHomeTheme.accentSky.opacity(0.32), lineWidth: 1)
        )
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("composer.browserContextChip")
    }
}

/// Shallow single-modal presenter for live & on-demand `Inspect Page`, shared by iOS/Duo (`ChatView`)
/// and macOS Home Window (`MacHomeChatView`). Hosted at a stable ancestor so ending a live reply
/// never dismisses an open inspector session.
struct CantripBrowserInspectorPresenter: ViewModifier {
    @ObservedObject var remote: CantripRemoteModel
    let onAttach: (CantripBrowserContextAttachment, String?) -> Void

    func body(content: Content) -> some View {
        #if os(iOS)
        content.fullScreenCover(isPresented: $remote.showingBrowserInspector) {
            CantripBrowserViewer(remote: remote, onDemand: true) { attachment in
                onAttach(attachment, remote.browserInspectorTargetSessionID)
            }
        }
        #else
        content.sheet(isPresented: $remote.showingBrowserInspector) {
            CantripBrowserViewer(remote: remote, onDemand: true) { attachment in
                onAttach(attachment, remote.browserInspectorTargetSessionID)
            }
            .frame(minWidth: 960, minHeight: 680)
        }
        #endif
    }
}
