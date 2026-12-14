import SwiftUI

struct HarnessProfileSection: View {
    let summary: HarnessTelemetrySummary

    private static let fields = [
        ("queueMS", "Queue"), ("contextMS", "Preparation"), ("firstTokenMS", "First token"),
        ("backendMS", "Backend"), ("generationEstimateMS", "Generation estimate"), ("toolMS", "Tools"),
        ("waitMS", "Waiting"), ("verificationMS", "Verification"), ("repairMS", "Repair"), ("wallMS", "Wall"),
        ("input", "Input tokens"), ("cached", "Cached tokens"), ("output", "Output tokens"), ("tools", "Tool calls"),
        ("repeatedReads", "Repeated reads"), ("modelCalls", "Model calls"), ("interruptions", "Interruptions"),
        ("repairs", "Repair turns")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Verification & timing").font(.subheadline.bold())
            if let n = summary.backendReportedCount, n > 0, let completed = summary.backendCompletionCount {
                Text("Backend response: \(completed) of \(n) completed")
            }
            if let counts = summary.acceptanceCounts, !counts.isEmpty {
                Text("Verification: \(counts["verified", default: 0]) verified · \(counts["partiallyVerified", default: 0]) partially verified · \(counts["unverified", default: 0]) unverified · \(counts["notRequired", default: 0]) not required")
            }
            Text("Generation estimates exclude tools and waits after the first token. Repairs overlap other phases. Missing measurements are omitted.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            ForEach(summary.trends ?? [], id: \.lane) { trend in
                DisclosureGroup("\(trend.lane.rawValue.capitalized) · \(trend.count) turns · p50 / p95") {
                    ForEach(Self.fields, id: \.0) { key, label in
                        if let pair = trend.metrics[key] {
                            let unit = key.hasSuffix("MS") ? " ms" : ""
                            LabeledContent(label, value: "\(pair.p50) / \(pair.p95)\(unit) · n=\(pair.count)")
                        }
                    }
                }
            }
            DisclosureGroup("Recent turns") {
                ForEach(Array((summary.recentTurns ?? []).enumerated()), id: \.offset) { _, row in
                    let labels = [row.timestamp.formatted(), row.tabKind?.rawValue,
                                  row.backendCompleted.map { "Backend response: " + ($0 ? "Complete" : "Incomplete") },
                                  row.acceptance.map { "Verification: " + $0.label }].compactMap { $0 }
                    Text(labels.joined(separator: " · ")).frame(maxWidth: .infinity, alignment: .leading)
                    let values = row.measurements
                    let metrics = Self.fields.compactMap { key, label in
                        values[key].map { "\(label): \($0)" + (key.hasSuffix("MS") ? " ms" : "") }
                    }
                    if !metrics.isEmpty {
                        Text(metrics.joined(separator: " · ")).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    Divider()
                }
            }
        }.font(.caption.monospacedDigit())
    }
}
