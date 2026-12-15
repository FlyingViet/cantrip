import SwiftUI

struct AdaptivePromptControl: View {
    @ObservedObject var settings: AppSettings

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            Toggle(AdaptivePrompt.settingLabel, isOn: $settings.adaptivePromptConstruction)
                .accessibilityHint(AdaptivePrompt.settingHelp)
                .accessibilityIdentifier("settings.field.\(AdaptivePrompt.preference)")
            Text(AdaptivePrompt.settingHelp)
                .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                .accessibilityHidden(true)
        }
    }
}

struct HarnessProfileSection: View {
    let summary: HarnessTelemetrySummary

    private static let fields = [
        ("queueMS", "Queue"), ("contextMS", "Preparation"), ("firstTokenMS", "First token"),
        ("backendMS", "Backend"), ("generationEstimateMS", "Generation estimate"), ("toolMS", "Tools"),
        ("waitMS", "Waiting"), ("verificationMS", "Verification"), ("repairMS", "Repair"), ("wallMS", "Wall"),
        ("input", "Input tokens"), ("cached", "Cached tokens"), ("output", "Output tokens"), ("tools", "Tool calls"),
        ("uncached", "Uncached input"), ("schemaTokens", "Tool schemas (provider-reported)"),
        ("estimatedUser", "≈ User"), ("estimatedAdded", "≈ Cantrip message additions"),
        ("estimatedRules", "≈ Project instructions"), ("estimatedMemory", "≈ Memory"),
        ("estimatedRetrieval", "≈ Retrieved context"), ("estimatedReplay", "≈ Prior conversation"),
        ("estimatedHandoff", "≈ Handoff"), ("estimatedSpecialists", "≈ Specialist directory"),
        ("estimatedResults", "≈ Tool-result tokens"), ("estimatedSchemas", "≈ Tool schemas (from bytes)"),
        ("repeatedReads", "Repeated reads"), ("modelCalls", "Model calls"), ("interruptions", "Interruptions"),
        ("repairs", "Repair turns")
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            AdaptivePromptControl(settings: .shared)
            Text("≈ marks estimates; components can overlap. Cache reuse is measured for the whole input, not individual sections.")
                .foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            if let groups = summary.promptComparisons, !groups.isEmpty {
                DisclosureGroup("Prompt efficiency by model and task") {
                    ForEach(groups) { group in
                        VStack(alignment: .leading, spacing: 3) {
                            Text("\(group.backend) · \(group.model) · \(group.effort) · \(group.job.rawValue) · \(group.style.rawValue)").bold()
                            Text(group.detail).foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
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
                DisclosureGroup("\(trend.lane.rawValue.capitalized) · \(trend.count) \(trend.count == 1 ? "turn" : "turns") · p50 / p95") {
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
                    if let prompt = row.profile?.prompt {
                        ForEach(Array(prompt.dispatches.enumerated()), id: \.offset) { _, plan in
                            Text("\(plan.backend) · \(plan.model) · \(plan.effort) · \(plan.choice.style.rawValue): \(plan.choice.reason.label)")
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                        if !prompt.calls.isEmpty {
                            DisclosureGroup("Model calls (\(prompt.calls.count) shown, \(prompt.omittedCalls) omitted)") {
                                ForEach(Array(prompt.calls.enumerated()), id: \.offset) { index, call in
                                    Text(Self.callLine(call, index: index)).frame(maxWidth: .infinity, alignment: .leading)
                                }
                            }
                        }
                    }
                    let values = row.measurements
                    if !values.isEmpty {
                        DisclosureGroup("Timing and token breakdown") {
                            ForEach(Self.fields, id: \.0) { key, label in
                                if let value = values[key] {
                                    LabeledContent(label, value: String(value) + (key.hasSuffix("MS") ? " ms" : ""))
                                        .monospacedDigit()
                                }
                            }
                        }
                    }
                    Divider()
                }
            }
        }
    }

    private static func callLine(_ call: BackendCallUsage, index: Int) -> String {
        let fields: [(String, Int?)] = [
            ("Input", call.input), ("Cached", call.cached), ("Uncached", call.uncachedInput), ("Output", call.output),
            ("System", call.system), ("Schemas", call.schemas), ("Conversation", call.conversation),
            ("≈ Results", call.estimatedResultTokens), ("≈ Schemas", call.estimatedSchemaTokens),
            ("First token ms", call.firstTokenMS)
        ]
        let values = fields.compactMap { label, value in value.map { "\(label) \($0)" } }
        return (["\(index + 1)" + (call.subagent == true ? " (subagent)" : "")] + values).joined(separator: " · ")
    }
}
