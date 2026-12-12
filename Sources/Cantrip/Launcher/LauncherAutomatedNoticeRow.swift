import SwiftUI
import AppKit

/// Compact, low-profile collapsible notice for automated wake-up prompts (`(Automated: …)`)
/// in macOS Launcher transcripts. Keeps the full raw prompt & log output inspectable on click.
struct LauncherAutomatedNoticeRow: View {
    let notice: AutomatedNotice
    var clock: String? = nil

    @State private var expanded = false
    @State private var copied = false

    private var accentColor: Color {
        switch notice.tone {
        case .success: return .green
        case .warning: return .orange
        case .neutral: return .secondary
        }
    }

    private var iconName: String {
        switch notice.kind {
        case .wait:
            switch notice.tone {
            case .success: return "clock.badge.checkmark"
            case .warning: return "clock.badge.exclamationmark"
            case .neutral: return "clock.arrow.circlepath"
            }
        case .scheduledStep:
            return notice.tone == .warning ? "clock.badge.exclamationmark" : "calendar.badge.clock"
        case .automated:
            return "bolt.circle"
        }
    }

    private var surfaceFill: Color {
        notice.tone == .warning ? Color.orange.opacity(0.08) : Color.primary.opacity(0.04)
    }

    private var borderStroke: Color {
        notice.tone == .warning ? Color.orange.opacity(0.32) : Color.primary.opacity(0.09)
    }

    private var accessibilitySummary: String {
        ([notice.summary, notice.statusChip, notice.durationChip, notice.earlierChip, clock]
            .compactMap { $0 })
            .joined(separator: ", ")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Button {
                withAnimation(.easeOut(duration: 0.15)) {
                    expanded.toggle()
                    if !expanded { copied = false }
                }
            } label: {
                HStack(spacing: 7) {
                    Image(systemName: iconName)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(accentColor)
                    Text(verbatim: notice.summary)
                        .font(.caption.weight(.medium))
                        .foregroundStyle(.primary.opacity(0.86))
                        .lineLimit(expanded ? nil : 1)
                        .truncationMode(.tail)
                        .frame(minWidth: 0, maxWidth: .infinity, alignment: .leading)
                    HStack(spacing: 5) {
                        if let chip = notice.statusChip {
                            chipView(chip, tint: notice.tone == .neutral ? .secondary : accentColor)
                        }
                        if let duration = notice.durationChip {
                            chipView(duration, tint: .secondary)
                        }
                        if let earlier = notice.earlierChip {
                            chipView(earlier, tint: .secondary)
                        }
                        if let clock {
                            Text(clock)
                                .font(.caption2)
                                .monospacedDigit()
                                .foregroundStyle(.tertiary)
                        }
                        Image(systemName: "chevron.right")
                            .font(.system(size: 9.5, weight: .semibold))
                            .foregroundStyle(.tertiary)
                            .rotationEffect(.degrees(expanded ? 90 : 0))
                    }
                    .fixedSize()
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(expanded ? "Hide full automated prompt and log output" : "Inspect full automated prompt and log output")
            .accessibilityLabel(accessibilitySummary)
            .accessibilityValue(expanded ? "Expanded" : "Collapsed")

            if expanded {
                Divider().opacity(0.45)
                expandedBody
            }
        }
        .background(surfaceFill, in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(borderStroke, lineWidth: 1)
        )
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func chipView(_ text: String, tint: Color) -> some View {
        Text(verbatim: text)
            .font(.caption2.weight(.semibold))
            .monospacedDigit()
            .foregroundStyle(tint)
            .padding(.horizontal, 6)
            .padding(.vertical, 1.5)
            .background(tint.opacity(0.12), in: Capsule())
    }

    private var expandedBody: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .center, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    if let detail = notice.detail, !detail.isEmpty {
                        Text(verbatim: detail)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    if let logPath = notice.logPath, !logPath.isEmpty {
                        Label((logPath as NSString).lastPathComponent, systemImage: "doc.text")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                            .help(logPath)
                    }
                }
                Spacer(minLength: 6)
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(TabMentions.plain(notice.rawText), forType: .string)
                    copied = true
                } label: {
                    Label(copied ? "Copied" : "Copy", systemImage: copied ? "checkmark" : "doc.on.doc")
                        .font(.caption2.weight(.medium))
                }
                .buttonStyle(.borderless)
                .foregroundStyle(.secondary)
            }

            ScrollView {
                Text(verbatim: TabMentions.plain(notice.rawText))
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.primary.opacity(0.9))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
            }
            .frame(maxHeight: 260)
            .background(Color.primary.opacity(0.045), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}
