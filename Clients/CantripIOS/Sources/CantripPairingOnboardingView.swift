import SwiftUI

/// Dedicated pairing-first onboarding experience for Cantrip Agent on iPhone and iPhone Duo.
/// Keeps Familiar's consumer onboarding (`FamiliarRootView`) completely independent while giving
/// Cantrip Agent users a fast, hinge-aware path to scan/paste a 5-minute single-use pairing QR
/// or configure a Mac manually.
struct CantripPairingOnboardingView: View {
    @ObservedObject var remote: CantripRemoteModel
    let onDefer: () -> Void
    let onOpenSettings: () -> Void
    @Environment(\.chatDisplayTraits) private var displayTraits
    @State private var showQuickPairSheet = false
    @State private var pendingManualFallback = false
    @State private var showManualPairSheet = false
    @State private var showHowItWorks = false

    var body: some View {
        GeometryReader { proxy in
            ScrollView {
                if displayTraits.isUnfoldedDuo && proxy.size.width >= 600 {
                    unfoldedDuoBody(totalWidth: proxy.size.width)
                } else {
                    compactBody
                }
            }
            .scrollBounceBehavior(.basedOnSize)
        }
        .sheet(isPresented: $showQuickPairSheet, onDismiss: {
            if pendingManualFallback {
                pendingManualFallback = false
                showManualPairSheet = true
            }
        }) {
            CantripQuickPairSheet(remote: remote) {
                pendingManualFallback = true
                showQuickPairSheet = false
            }
        }
        .sheet(isPresented: $showManualPairSheet) {
            SettingsPairMacSheet(remote: remote)
        }
    }

    // MARK: - Folded / Compact iPhone Layout (~382pt and standard iPhones)

    private var compactBody: some View {
        VStack(alignment: .leading, spacing: 20) {
            heroSection
            stepsSection
            actionsSection
            reassuranceFooter
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 28)
        .frame(maxWidth: 520, alignment: .leading)
        .frame(maxWidth: .infinity)
    }

    // MARK: - Hinge-Aware Unfolded iPhone Duo Layout (Upright + Landscape)

    private func unfoldedDuoBody(totalWidth: CGFloat) -> some View {
        let split = SettingsDuoSplitLayout.metrics(
            totalWidth: totalWidth,
            isLandscape: displayTraits.isLandscape,
            hingeWidth: SettingsDuoSplitLayout.defaultHingeWidth
        )
        return HStack(alignment: .top, spacing: 0) {
            VStack(alignment: .leading, spacing: 20) {
                heroSection
                reassuranceFooter
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 36)
            .frame(width: split.leadingWidth, alignment: .leading)

            if split.hingeGap > 0 {
                // Keep the upright Duo physical hinge clear of text, cards, and interactive controls.
                Color.clear
                    .frame(width: split.hingeGap)
                    .accessibilityHidden(true)
            } else {
                Divider()
            }

            VStack(alignment: .leading, spacing: 20) {
                stepsSection
                actionsSection
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 36)
            .frame(width: split.trailingWidth, alignment: .leading)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Shared Sections

    private var heroSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Image(systemName: "laptopcomputer.and.iphone")
                .font(.system(size: 44, weight: .medium))
                .foregroundStyle(.tint)
                .accessibilityHidden(true)
            Text("Pair with your Mac")
                .font(.title2.weight(.bold))
                .accessibilityIdentifier("onboarding.ios.title")
            Text("Cantrip Agent connects directly to Cantrip running on your Mac over encrypted local Wi-Fi or your private Tailscale network.")
                .font(.callout)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var stepsSection: some View {
        VStack(alignment: .leading, spacing: 12) {
            stepRow(
                number: "1",
                title: "Open Cantrip on your Mac",
                detail: "In Settings › Devices (or Step 3 of the Mac Setup Wizard), turn on Remote Control and show a pairing code."
            )
            stepRow(
                number: "2",
                title: "Scan or paste the single-use code",
                detail: "Point your iPhone Camera at the Mac's QR code, or paste the 5-minute single-use pairing link below. Your long-lived bearer token is never encoded in the QR."
            )
            stepRow(
                number: "3",
                title: "Chat, monitor tabs, and steer runs",
                detail: "Your sessions and tools run from your Mac — local models stay entirely on-device, and cloud backends only receive what you send to them."
            )
        }
    }

    private func stepRow(number: String, title: String, detail: String) -> some View {
        HStack(alignment: .top, spacing: 12) {
            Text(number)
                .font(.caption.weight(.bold))
                .foregroundStyle(.primary)
                .frame(width: 24, height: 24)
                .background(.quaternary, in: Circle())
                .overlay(Circle().strokeBorder(.secondary.opacity(0.45), lineWidth: 1))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 3) {
                Text(title)
                    .font(.subheadline.weight(.semibold))
                    .fixedSize(horizontal: false, vertical: true)
                Text(detail)
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(12)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(.quaternary.opacity(0.35), in: RoundedRectangle(cornerRadius: 12))
    }

    private var actionsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Button {
                showQuickPairSheet = true
            } label: {
                Label("Scan or Paste Pairing Code", systemImage: "qrcode.viewfinder")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.large)
            .accessibilityIdentifier("onboarding.ios.pairButton")

            HStack(spacing: 10) {
                Button {
                    onDefer()
                } label: {
                    Text("Finish later")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("onboarding.ios.finishLater")

                Button {
                    onOpenSettings()
                } label: {
                    Text("Open Settings")
                        .frame(maxWidth: .infinity)
                }
                .buttonStyle(.bordered)
                .controlSize(.regular)
                .accessibilityIdentifier("onboarding.ios.openSettings")
            }
        }
    }

    private var reassuranceFooter: some View {
        DisclosureGroup(isExpanded: $showHowItWorks) {
            Text("Remote Control on your Mac stays OFF by default until you explicitly enable it. You can revoke pending pairing codes or rotate your Mac's token at any time from Settings › Devices.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .padding(.top, 4)
        } label: {
            Label("How pairing stays private", systemImage: "lock.shield")
                .font(.footnote.weight(.medium))
                .foregroundStyle(.secondary)
        }
    }
}

/// Primary pairing-first sheet: redeems a 5-minute single-use `cantripagent://pair?v=1&ticket=ctpt_...`
/// link (scanned via iPhone Camera or pasted from the Mac) via `POST /api/v1/pair/exchange`, keeping
/// legacy manual host+token entry strictly secondary.
struct CantripQuickPairSheet: View {
    @ObservedObject var remote: CantripRemoteModel
    let onOpenManual: () -> Void
    @Environment(\.dismiss) private var dismiss
    @State private var linkText = ""
    @State private var pairing = false
    @State private var errorMessage: String?

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    HStack(alignment: .top, spacing: 12) {
                        Image(systemName: "camera.viewfinder")
                            .font(.title2)
                            .foregroundStyle(.tint)
                            .accessibilityHidden(true)
                        VStack(alignment: .leading, spacing: 4) {
                            Text("Scan QR with iPhone Camera")
                                .font(.subheadline.weight(.semibold))
                            Text("Point your Camera at the QR code in Cantrip on your Mac and tap the Cantrip banner to pair automatically with a 5-minute single-use ticket.")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.vertical, 4)
                } header: {
                    Text("Fastest on iPhone")
                }

                Section {
                    TextField("cantripagent://pair?v=1&ticket=ctpt_…", text: $linkText, axis: .vertical)
                        .lineLimit(2...4)
                        #if os(iOS)
                        .textInputAutocapitalization(.never)
                        .keyboardType(.URL)
                        #endif
                        .autocorrectionDisabled()
                        .accessibilityIdentifier("onboarding.ios.pairLinkField")

                    Button {
                        Task { await redeemLink() }
                    } label: {
                        if pairing {
                            HStack(spacing: 8) {
                                ProgressView().controlSize(.small)
                                Text("Redeeming single-use code…")
                            }
                        } else {
                            Text("Redeem Pairing Code & Connect")
                        }
                    }
                    .disabled(pairing || linkText.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                    .accessibilityIdentifier("onboarding.ios.redeemButton")

                    if let errorMessage {
                        Text(errorMessage)
                            .font(.footnote)
                            .foregroundStyle(.primary)
                            .accessibilityIdentifier("onboarding.ios.pairError")
                    }
                } header: {
                    Text("Or paste a pairing link")
                } footer: {
                    Text("Copy the single-use link from Settings › Devices › Show Pairing Code (or `cantrip pair`) on your Mac.")
                }

                Section {
                    Button("Enter host address & token manually…") {
                        onOpenManual()
                    }
                    .accessibilityIdentifier("onboarding.ios.manualFallback")
                }
            }
            .navigationTitle("Pair with Mac")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
            }
        }
    }

    @MainActor
    private func redeemLink() async {
        errorMessage = nil
        let trimmed = linkText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed), let parsed = CantripPairingLink.parse(url) else {
            errorMessage = "That doesn't look like a Cantrip pairing link (expected cantripagent://pair?v=1&…)."
            return
        }
        let link: CantripPairingLink
        switch parsed {
        case .success(let value): link = value
        case .failure(let err):
            errorMessage = err.localizedDescription
            return
        }
        pairing = true
        defer { pairing = false }
        do {
            _ = try await remote.pair(with: link)
            dismiss()
        } catch {
            errorMessage = error.localizedDescription
        }
    }
}
