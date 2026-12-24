import Foundation

/// Whether a handoff counts as done for the work that depends on it: a queued handoff that names it
/// ("Depends on:"), an `onComplete` follow-up, a goal's milestone. Its turn ending isn't enough:
/// one with unmet items, an unconfirmed result or a decision only the user can make holds them, and
/// lets them go by itself once a later check finds it met. Only named dependents are held; other
/// work goes round them, and Send now starts one anyway. Docs: cantrip-home.md "Handoffs".
enum CantripHandoffRelease {
    enum Standing: Equatable {
        case released
        /// Still running, or its result is being checked.
        case pending(String)
        /// Ended without being done; the text says why.
        case held(String)

        var reason: String? {
            switch self {
            case .released: return nil
            case .pending(let reason), .held(let reason): return reason
            }
        }
    }

    static func standing(_ handoff: CantripHomeDelegation) -> Standing {
        let name = "“\(handoff.summary.prefix(80))”"
        func held(_ why: String, _ note: String?) -> Standing {
            let note = note?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return .held("Held: \(name) \(why)" + (note.isEmpty ? "." : ": \(note.prefix(200))"))
        }
        switch handoff.status {
        case .queued, .running: return .pending("Runs once \(name) is done.")
        case .failed: return held("failed", handoff.error)
        case .cancelled: return held("was stopped before it finished", handoff.error)
        case .completed: break
        }
        switch handoff.doneWhenState {
        case .met?, nil: return .released
        case .checking?: return .pending("Runs once \(name) is done.")
        case .unchecked?:
            // A check that couldn't run says nothing about the work: a router outage holds nobody.
            return CantripHomeDoneWhen.checkFailed(handoff.doneWhenState, history: handoff.doneWhenHistory)
                ? .released : held("isn't confirmed as done", handoff.doneWhenNote)
        case .notMet?:
            switch handoff.doneWhenWaiting {
            // Everything its tab could do is done; an install or a later run only proves it.
            case .install?, .schedule?: return .released
            case .user?: return held("waits for you", handoff.doneWhenNote)
            case nil: return held("isn't finished", handoff.doneWhenNote)
            }
        }
    }

    /// The handoffs `text` says it runs after ("Depends on: Phase 3 (handoff 3FD533D1)"): by ID, or by
    /// exact summary, the newest. Other words name no handoff and hold nothing. One merged into
    /// another handoff stands for that one.
    static func upstreams(of text: String, itemID: UUID?, among handoffs: [CantripHomeDelegation]) -> [CantripHomeDelegation] {
        let needs = ChatSession.extractDependencies(from: [text])
        guard !needs.isEmpty else { return [] }
        let own = handoffs.last { $0.prompt == text && (itemID == nil || $0.queueItemID == nil || $0.queueItemID == itemID) }
        let others = handoffs.filter { $0.id != own?.id }
        var found: [CantripHomeDelegation] = []
        func add(_ handoff: CantripHomeDelegation?) {
            guard var handoff else { return }
            var seen: Set<UUID> = [handoff.id]
            while let into = handoff.mergedIntoID, seen.insert(into).inserted, let next = others.first(where: { $0.id == into }) {
                handoff = next
            }
            if !found.contains(where: { $0.id == handoff.id }) { found.append(handoff) }
        }
        add(own?.dependsOnHandoffID.flatMap { id in others.first { $0.id == id } })
        for need in needs {
            let ids = handoffIDs(in: need)
            guard ids.isEmpty else {
                for id in ids { add(others.last { $0.id.uuidString.hasPrefix(id) }) }
                continue
            }
            let words = need.replacingOccurrences(of: " (it runs after that, not in a child tab)", with: "")
            for part in [words] + words.components(separatedBy: "; ") {
                let name = part.trimmingCharacters(in: .whitespacesAndNewlines)
                add(others.last { !name.isEmpty && $0.summary.caseInsensitiveCompare(name) == .orderedSame })
            }
        }
        return found
    }

    /// Handoff IDs in a dependency: whole, or their first 8 characters as Cantrip writes them.
    static func handoffIDs(in need: String) -> [String] {
        let pattern = #"(?<![0-9A-Za-z-])[0-9A-Fa-f]{8}(?:-[0-9A-Fa-f]{4}){3}-[0-9A-Fa-f]{12}(?![0-9A-Za-z])|(?<=handoff |handoff ID )[0-9A-Fa-f]{8}(?![0-9A-Za-z-])"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive) else { return [] }
        return regex.matches(in: need, range: NSRange(need.startIndex..., in: need))
            .compactMap { Range($0.range, in: need).map { need[$0].uppercased() } }
    }

    /// What holds `text` back now; nil when it may start.
    static func hold(on text: String, itemID: UUID?, among handoffs: [CantripHomeDelegation]) -> Standing? {
        let standings = upstreams(of: text, itemID: itemID, among: handoffs).map(standing).filter { $0 != .released }
        // An ended one is the reason to show: the others may still finish by themselves.
        return standings.first { if case .held = $0 { return true } else { return false } } ?? standings.first
    }
}
