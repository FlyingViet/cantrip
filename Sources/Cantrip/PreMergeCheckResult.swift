import Foundation

extension ChildTabMerge {
    enum PreMergeCheckResult: Equatable {
        case skipped
        case passed(label: String)
        case failed(label: String, detail: String)
        /// Stopped at its time limit before it could say anything about the change. Held like a
        /// failure (nothing merges, and it isn't tried again by itself), but never called one.
        case timedOut(label: String, detail: String)
        /// A gate couldn't judge the commit yet (the Mac too busy for a timing gate, no build slot
        /// or Simulator free, the branch moved, an outside kill). Nothing merges and nothing is
        /// held for a fix: the merge is tried again, and gates that passed aren't run again.
        case deferred(label: String, detail: String)

        /// How it ended, as logs and notes say it.
        var verdict: String {
            switch self {
            case .skipped: return "skipped"
            case .passed: return "passed"
            case .failed: return "failed"
            case .timedOut: return "timed out"
            case .deferred: return "deferred"
            }
        }

        /// What a held merge says after "Waiting: "; empty when this doesn't hold one.
        var heldNote: String {
            switch self {
            case .failed(let label, let detail):
                return "pre-merge check (\(label)) failed: \(detail). Fix in the child tab and commit, or choose Try Again."
            case .timedOut(let label, let detail):
                return "pre-merge check (\(label)\(timedOutMark)\(detail). Choose Try Again, or fix what makes it slow in the child tab and commit."
            case .skipped, .passed, .deferred:
                return ""
            }
        }
    }

    /// In the note of a merge held by a check that ran out of time, and of a failed one.
    static let timedOutMark = ") timed out: "
    static let failedMark = ") failed: "

    static func timeoutDetail(_ limit: TimeInterval) -> String {
        "it was stopped at its limit of \(Int(limit.rounded())) s before it finished, so it says nothing about the change"
    }

    /// The gate's own words ("timed out after 240s"), never the tail of its output: that is
    /// whatever the compiler was printing when it was stopped.
    static func timeoutDetail(_ entry: TieredGateRunEntry, others: [String]) -> String {
        let summary = entry.summary.components(separatedBy: "timed out after ").last ?? ""
        return "it was stopped after \(summary), so it says nothing about the change"
            + (others.isEmpty ? "" : " (also timed out: \(others.joined(separator: ", ")))")
    }

    /// The note on a merge whose gates couldn't judge the commit yet (see `PreMergeCheckResult.deferred`).
    static func deferredNote(label: String, detail: String) -> String {
        label == GatesApproval.label ? "Waiting for your approval: \(detail)"
            : "Waiting: pre-merge check (\(label)) hasn't finished: \(detail). Cantrip tries again on its own; the gates that passed are kept."
    }
}
