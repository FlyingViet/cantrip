import SwiftUI

// Non-blocking Goal Decision Queue models & compact 1-tap watchOS card.
// Mirrors /api/v1/watch/decisions and /api/v1/watch/decisions/<id>/resolve on the Cantrip Mac host.

struct WatchDecisionOption: Codable, Equatable, Identifiable, Sendable {
    let id: String
    let label: String
    var detail: String? = nil
    var recommended: Bool? = nil
}

struct WatchPendingDecision: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var goalID: String? = nil
    let goalTitle: String
    var milestoneTitle: String? = nil
    let title: String
    let contextSummary: String
    let options: [WatchDecisionOption]
    var recommendedOptionID: String? = nil
    let riskLevel: String
}

struct WatchDecisionsResponse: Codable, Equatable, Sendable {
    let decisions: [WatchPendingDecision]
}

struct WatchDecisionResolveResponse: Codable, Equatable, Sendable {
    let resolved: Bool?
    let decisions: [WatchPendingDecision]?
}

struct WatchDecisionCardView: View {
    let decision: WatchPendingDecision
    let isBusy: Bool
    let onSelect: (String) -> Void

    @State private var confirmingOption: WatchDecisionOption?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .top, spacing: 5) {
                Image(systemName: decision.riskLevel == "high" ? "exclamationmark.shield.fill" : "questionmark.circle.fill")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(decision.riskLevel == "high" ? Color.red : Color(red: 1.0, green: 0.72, blue: 0.26))
                    .padding(.top, 1)
                VStack(alignment: .leading, spacing: 2) {
                    Text(decision.goalTitle)
                        .font(.system(size: 10, weight: .semibold))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Text(decision.title)
                        .font(.footnote.weight(.bold))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer(minLength: 2)
            }

            if decision.riskLevel == "high" {
                Text("High risk · confirm tap")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(red: 1.0, green: 0.56, blue: 0.56))
            }

            if !decision.contextSummary.isEmpty {
                Text(decision.contextSummary)
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
            }

            VStack(spacing: 5) {
                ForEach(decision.options) { option in
                    let isRec = option.recommended == true || option.id == decision.recommendedOptionID
                    Button {
                        if decision.riskLevel == "high" {
                            confirmingOption = option
                        } else {
                            onSelect(option.id)
                        }
                    } label: {
                        HStack(spacing: 6) {
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.label)
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(isRec ? .black : .white)
                                    .lineLimit(2)
                                    .multilineTextAlignment(.leading)
                                if let detail = option.detail, !detail.isEmpty {
                                    Text(detail)
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(isRec ? .black.opacity(0.82) : .white.opacity(0.85))
                                        .lineLimit(1)
                                }
                            }
                            Spacer(minLength: 2)
                            if isBusy {
                                ProgressView()
                                    .controlSize(.mini)
                            } else if isRec {
                                Image(systemName: "star.fill")
                                    .font(.system(size: 9.5, weight: .bold))
                                    .foregroundStyle(.black.opacity(0.85))
                            }
                        }
                        .padding(.horizontal, 10)
                        .padding(.vertical, 7)
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                        .background(
                            isRec ? Color(red: 1.0, green: 0.78, blue: 0.30) : Color.white.opacity(0.14),
                            in: RoundedRectangle(cornerRadius: 11, style: .continuous)
                        )
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }
            }
        }
        .padding(9)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            LinearGradient(
                colors: [Color(red: 0.24, green: 0.16, blue: 0.06), Color(red: 0.13, green: 0.10, blue: 0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        )
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(
                    decision.riskLevel == "high" ? Color.red.opacity(0.80) : Color.orange.opacity(0.75),
                    lineWidth: 1.5
                )
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Decision: \(decision.title)")
        .confirmationDialog(
            "Confirm choice?",
            isPresented: Binding(
                get: { confirmingOption != nil },
                set: { if !$0 { confirmingOption = nil } }
            ),
            titleVisibility: .visible
        ) {
            if let opt = confirmingOption {
                Button("Apply \(opt.label)", role: .destructive) {
                    confirmingOption = nil
                    onSelect(opt.id)
                }
            }
            Button("Cancel", role: .cancel) { confirmingOption = nil }
        } message: {
            Text(decision.title)
        }
    }
}
