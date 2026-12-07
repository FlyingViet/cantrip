import SwiftUI

/// Concept 1 floating rounded multi-line composer card used in Cantrip Home and project tabs
/// across macOS and iOS/iPad/Duo. Leaves the legacy `ChatComposer` untouched for the compact
/// Option-Space launcher panel and existing layout tests.
struct CantripFloatingComposer<
    AttachControl: View,
    MessageField: View,
    TrailingControls: View,
    Accessory: View
>: View {
    let showsMentionButton: Bool
    let showsSlashButton: Bool
    let isDisabled: Bool
    let onInsertMention: () -> Void
    let onInsertSlash: () -> Void
    @ViewBuilder var attach: () -> AttachControl
    @ViewBuilder var message: () -> MessageField
    @ViewBuilder var trailing: () -> TrailingControls
    @ViewBuilder var accessory: () -> Accessory

    var body: some View {
        VStack(spacing: 0) {
            accessory()
            VStack(alignment: .leading, spacing: 6) {
                message()
                    .padding(.horizontal, 4)
                HStack(spacing: 6) {
                    leftToolbar
                    Spacer(minLength: 6)
                    HStack(spacing: 6) {
                        trailing()
                    }
                }
            }
            .padding(.horizontal, 13)
            .padding(.top, 10)
            .padding(.bottom, 9)
        }
        .buttonStyle(.plain)
        .background(CantripHomeTheme.composerSurface, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.11), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.32), radius: 14, y: 6)
        .accessibilityIdentifier("chat.composer")
    }

    private var leftToolbar: some View {
        HStack(spacing: 3) {
            attach()
            if showsMentionButton {
                Button(action: onInsertMention) {
                    Image(systemName: "at")
                        .font(.system(size: 13.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .help("Mention another tab (@)")
                .accessibilityLabel("Mention tab")
                .accessibilityIdentifier("composer.mention")
            }
            if showsSlashButton {
                Button(action: onInsertSlash) {
                    Text("/")
                        .font(.system(size: 14, weight: .semibold, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .frame(width: 28, height: 28)
                        .contentShape(RoundedRectangle(cornerRadius: 7, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isDisabled)
                .help("Slash commands and skills (/)")
                .accessibilityLabel("Slash commands")
                .accessibilityIdentifier("composer.slash")
            }
        }
    }
}

/// Compact chip inside the floating composer bar for delivery mode (`Auto ⌄`).
struct CantripComposerDeliveryChip: View {
    @Binding var deliveryMode: CantripDeliveryMode
    var isDisabled: Bool = false

    var body: some View {
        Menu {
            Picker("Delivery", selection: $deliveryMode) {
                ForEach(CantripDeliveryMode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(deliveryMode.title)
                    .lineLimit(1)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .opacity(0.75)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.78))
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .disabled(isDisabled)
        .help("Delivery: how a message reaches a working tab")
        .accessibilityIdentifier("cantrip-delivery-picker")
        .accessibilityLabel("Delivery mode")
        .accessibilityValue(deliveryMode.title)
    }
}

/// Compact chip inside the floating composer bar showing the real active backend/model and opening Model Settings.
struct CantripComposerModelChip: View {
    let label: String
    let isPrivateLocal: Bool
    var isDisabled: Bool = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 4) {
                Image(systemName: isPrivateLocal ? "lock.shield.fill" : "sparkles")
                    .font(.system(size: 11, weight: .medium))
                    .foregroundStyle(isPrivateLocal ? CantripHomeTheme.connectedGreen : CantripHomeTheme.accentSky)
                Text(label)
                    .lineLimit(1)
                    .truncationMode(.tail)
                Image(systemName: "chevron.down")
                    .font(.system(size: 9.5, weight: .semibold))
                    .opacity(0.75)
            }
            .font(.system(size: 12, weight: .medium))
            .foregroundStyle(Color.primary.opacity(0.84))
            .padding(.horizontal, 9)
            .frame(height: 28)
            .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.08), lineWidth: 1)
            )
            .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .help(isPrivateLocal ? "Private Local settings" : "Model & backend settings (⌘;)")
        .accessibilityLabel(isPrivateLocal ? "Private Local settings" : "Model settings: \(label)")
        .accessibilityIdentifier("composer.modelChip")
    }
}

/// Rounded blue Send button matching Concept 1.
struct CantripComposerSendButton: View {
    let isBusy: Bool
    let canSend: Bool
    let accessibilityLabel: String
    let action: () -> Void

    var body: some View {
        Group {
            if isBusy {
                ProgressView()
                    .controlSize(.small)
                    .frame(width: 28, height: 28)
            } else {
                Button(action: action) {
                    Image(systemName: "arrow.up")
                        .font(.system(size: 13.5, weight: .bold))
                        .foregroundStyle(canSend ? .white : Color.white.opacity(0.35))
                        .frame(width: 28, height: 28)
                        .background(
                            canSend ? CantripHomeTheme.accentBlue : Color.white.opacity(0.08),
                            in: RoundedRectangle(cornerRadius: 8, style: .continuous)
                        )
                        .contentShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .help("Send (Return)")
                .accessibilityLabel(accessibilityLabel)
                .accessibilityIdentifier("composer.send")
            }
        }
    }
}
