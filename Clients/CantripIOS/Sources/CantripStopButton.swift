import SwiftUI

struct CantripStopButton: View {
    let session: CantripRemoteSession?
    let isConnected: Bool
    let isMutating: Bool
    let isStopping: Bool
    var iconOnly = false
    var compact = false
    let onStop: (String) -> Void

    var isVisible: Bool {
        session != nil && (session?.isStreaming == true || isStopping)
    }

    var isEnabled: Bool {
        session?.isStreaming == true && isConnected && !isMutating && !isStopping
    }

    var body: some View {
        if let session, isVisible {
            Button(role: .destructive) {
                onStop(session.id)
            } label: {
                HStack(spacing: 4) {
                    if isStopping {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.75)
                            .frame(width: 12, height: 12)
                    } else {
                        Image(systemName: "stop.fill")
                    }
                    if !iconOnly {
                        Text(isStopping ? "Stopping..." : "Stop")
                            .lineLimit(1)
                            .minimumScaleFactor(0.65)
                    }
                }
                .font(.caption.weight(.semibold))
                .dynamicTypeSize(...DynamicTypeSize.xxxLarge)
                .frame(width: (compact && iconOnly) ? 28 : (iconOnly ? 24 : nil),
                       height: (compact && iconOnly) ? 28 : (iconOnly ? 24 : nil))
                .padding(.horizontal, (compact && iconOnly) ? 0 : (iconOnly ? 6 : 8))
                .padding(.vertical, (compact && iconOnly) ? 0 : 6)
                .background(.red.opacity(isEnabled ? 0.16 : 0.06),
                            in: (compact && iconOnly)
                                ? AnyShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                                : AnyShape(Capsule()))
                .frame(minWidth: (compact && iconOnly) ? 28 : 44, minHeight: (compact && iconOnly) ? 28 : 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .foregroundStyle(isEnabled ? Color.red : Color.secondary)
            .tint(.red)
            .disabled(!isEnabled)
            .accessibilityLabel(isStopping ? "Stopping Cantrip prompt" : "Stop current Cantrip prompt")
            .accessibilityHint("Stops work on this tab and clears its queued prompts. Keeps the conversation.")
            .accessibilityIdentifier("cantrip.stop")
        }
    }
}
