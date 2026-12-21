import Foundation

/// A tab parked on a waiter (`cantrip schedule wait`) holds its queue: what it queued may need
/// the waiter's result. The wait holds only what depends on it, though. A Cantrip Home handoff
/// that doesn't say it depends on other work (`dependsOn`) starts in a child tab while the tab
/// waits, as far as `ChildTabCapacity` and its files allow; one that does stays queued and its
/// row names the wait. The user's own queued messages keep their place: Queue means "after this".
/// Docs: sessions-and-council.md "Waits and the queue".
extension ChildTabCoordinator {
    static let independentOfWaitReason = "Independent of this tab's wait: starts in a child tab"

    /// "Waits for “Keeps a day of measurements” to end: its handoff depends on it (dependsOn)".
    /// A `dependsOn` that names a wait (`wait:1A2B3C4D`) is matched to it; any other dependency
    /// waits for the tab's turn, which comes when its waits have ended.
    static func dependsOnWaitReason(_ text: String, waits: [RegisteredWait]) -> String {
        let label = "\n\n" + CantripHomeHandoffBrief.dependsOnLabel
        let depends = text.range(of: label).map { String(text[$0.upperBound...].prefix(400)) } ?? ""
        let named = waits.first { wait in
            depends.range(of: "wait:" + wait.id.uuidString.prefix(8), options: .caseInsensitive) != nil
        }
        if let named { return "Waits for “\(named.title)” to end: its handoff depends on that wait (dependsOn)" }
        let titles = waits.map { "“\($0.title)”" }.joined(separator: ", ")
        return "Runs in order when this tab's wait ends (\(titles)): its handoff depends on other work here (dependsOn)"
    }

    /// Plans the queue of a tab that isn't working and is parked on a wait, where the planner's
    /// answer is missing or said only "after the current task" (there is none: the tab waits).
    /// Each queued handoff is decided once; what auto-fork says afterwards stands.
    func planQueueOfWaitingParent(_ parent: ChatSession) {
        guard !parent.isStreaming else { return }
        let waits = parent.queueHoldingActiveWaits
        guard !waits.isEmpty else { return }
        for item in parent.queued where item.waitNotice == nil && !parent.isDeliveringQueued(item.id) {
            let text = item.text.trimmingCharacters(in: .whitespacesAndNewlines)
            let plan = parent.queuePlans[item.id]
            if text.contains("\n\n" + CantripHomeHandoffBrief.dependsOnLabel) {
                let reason = Self.dependsOnWaitReason(text, waits: waits)
                guard plan?.reason != reason, plan != nil || !parent.planningInFlight else { continue }
                parent.adjustQueuePlan(item.id, plan?.explained(reason, kind: .queue)
                    ?? QueuePlan(kind: .queue, reason: reason, title: Self.handoffTitle(text), repo: nil, touches: []))
                continue
            }
            guard CantripHomeHandoffBrief.isIndependentHandoff(text), !waitPlanned.contains(item.id) else { continue }
            if let plan {
                // The planner's "after the current task" or "same project": the tab's only current task is its wait.
                guard plan.kind == .queue || plan.kind == .batch,
                      plan.after == nil, plan.afterChild == nil else { continue }
                waitPlanned.insert(item.id)
                parent.adjustQueuePlan(item.id, plan.explained(Self.independentOfWaitReason, kind: .fork))
            } else if !parent.planningInFlight {
                // No planner (none configured, or it failed): the handoff's own word decides.
                waitPlanned.insert(item.id)
                parent.adjustQueuePlan(item.id, QueuePlan(kind: .fork, reason: Self.independentOfWaitReason,
                                                          title: Self.handoffTitle(text),
                                                          repo: Self.handoffRepo(text), touches: []))
            }
        }
    }

    /// A short name for a handoff without a planner's title: its Goal line, or its first words.
    static func handoffTitle(_ text: String) -> String {
        let lines = text.components(separatedBy: .newlines).map { $0.trimmingCharacters(in: .whitespaces) }
        let goal = lines.first { $0.hasPrefix("Goal:") }.map { String($0.dropFirst(5)) }
            ?? lines.first { !$0.isEmpty && !$0.hasPrefix("(") } ?? "Handoff"
        return Self.title(from: goal.trimmingCharacters(in: .whitespaces))
    }

    /// A repository named in the handoff brief when the parent's folder isn't one.
    static func handoffRepo(_ text: String) -> String? {
        ChildTabRepositories.repository(mentionedIn: [text]).map { ($0 as NSString).lastPathComponent }
    }
}
