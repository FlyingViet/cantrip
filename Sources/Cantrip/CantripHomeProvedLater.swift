import Foundation

/// Proofs of a handoff that can only exist after its turn: an install going live, a scheduled run,
/// the user's go, or time passing (`provedLater` on a `cantrip-delegate` block). The check at the end
/// of the turn grades only `doneWhen`. Each of these waits on the handoff instead, and Cantrip checks
/// it itself at `checkAt` through one Upcoming step: it reads what the tab (or, for a child tab, its
/// parent) said since and grades just that item. Nothing here ever sends work back to a tab.
/// Docs: cantrip-home.md "Handoffs".
enum CantripHomeProvedLater {
    static let maximumItems = 6
    static let textLimit = 400
    /// A scheduled check runs no sooner than this after the handoff finishes, and no later than
    /// the handoff log keeps the handoff.
    static let minimumDelay: TimeInterval = 300
    static let maximumDelay: TimeInterval = 30 * 86_400
    static let defaultDelay: TimeInterval = 24 * 3_600
    /// After its scheduled check, an item still waiting is graded again when its tab says something
    /// new, for this long and at most `maximumChecks` times in all.
    static let followUpWindow = CantripHomeDoneWhen.recheckWindow
    static let maximumChecks = CantripHomeDoneWhen.maximumRechecks
    /// Starts the section of a handoff's prompt that lists them (before "Done when:", so no build's
    /// checker reads them as criteria).
    static let sectionPrefix = "Proved later ("
    static let sectionLead = sectionPrefix + "not part of this check: Cantrip checks each one itself "
        + "later, so finish without them and don't report them as missing):"

    /// What an item waits for.
    enum Kind: String, Codable, Equatable, CaseIterable {
        /// A build has to install before the proof can exist.
        case install
        /// A scheduled run has to happen first.
        case schedule
        /// The user, or someone outside (an approval, a decision, a login, a device, a review).
        case user
        /// Time has to pass (a day of use, a soak).
        case time

        /// Home's own word for it, or the nearest kind.
        init(_ word: String) {
            let value = word.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let kind = Kind(rawValue: value) { self = kind; return }
            switch value {
            case "deploy", "release", "restart", "update", "build", "testflight": self = .install
            case "scheduled", "cron", "run", "job", "nightly": self = .schedule
            case "approval", "review", "decision", "login", "device", "external", "outside": self = .user
            default: self = .time
            }
        }

        init(from decoder: Decoder) throws {
            // A kind from a newer build still waits for something.
            self = Kind((try? decoder.singleValueContainer().decode(String.self)) ?? "")
        }

        /// "waiting on an install".
        var phrase: String {
            switch self {
            case .install: return "an install"
            case .schedule: return "a scheduled run"
            case .user: return "you"
            case .time: return "time"
            }
        }

        /// The name `cantrip handoffs` uses when this is what a handoff waits for.
        var label: String { "waiting" + rawValue.prefix(1).uppercased() + rawValue.dropFirst() }
    }

    enum State: String, Codable, Equatable {
        case waiting, met
        /// A later reply shows it failing (never just missing proof: that keeps waiting).
        case failed

        init(from decoder: Decoder) throws {
            self = State(rawValue: (try? decoder.singleValueContainer().decode(String.self)) ?? "") ?? .waiting
        }
    }

    /// One item as Home writes it: `{"text","kind","checkAfter"}`, or just its text.
    struct Proposal: Decodable, Equatable {
        var text: String
        var kind: Kind
        /// "+24h", "22:35" or a date; nil for a day after the handoff finishes.
        var checkAfter: String?

        init(text: String, kind: Kind, checkAfter: String? = nil) {
            self.text = text
            self.kind = kind
            self.checkAfter = checkAfter
        }

        private enum CodingKeys: String, CodingKey { case text, item, proof, kind, checkAfter }

        init(from decoder: Decoder) throws {
            if let plain = try? decoder.singleValueContainer().decode(String.self) {
                self.init(text: plain, kind: .time)
                return
            }
            let container = try decoder.container(keyedBy: CodingKeys.self)
            let text = try container.decodeIfPresent(String.self, forKey: .text)
                ?? container.decodeIfPresent(String.self, forKey: .item)
                ?? container.decodeIfPresent(String.self, forKey: .proof) ?? ""
            let kind = (try? container.decodeIfPresent(String.self, forKey: .kind)) ?? nil
            var after = (try? container.decodeIfPresent(String.self, forKey: .checkAfter)) ?? nil
            // A bare number is hours.
            if after == nil, let hours = (try? container.decodeIfPresent(Double.self, forKey: .checkAfter)) ?? nil, hours > 0 {
                after = "+\(Int(hours.rounded(.up)))h"
            }
            self.init(text: text, kind: Kind(kind ?? ""), checkAfter: after)
        }
    }

    /// One item on a handoff, with how its check stands.
    struct Item: Codable, Equatable, Identifiable {
        var id: UUID
        var text: String
        var kind: Kind
        /// As Home wrote it; a relative time counts from when the handoff finishes.
        var checkAfter: String?
        var state: State
        /// When its scheduled check runs; set once the handoff has finished.
        var checkAt: Date?
        /// The Upcoming step that runs that check.
        var stepID: UUID?
        /// The checker's note on the latest check (untrusted, plain text).
        var note: String?
        var checkedAt: Date?
        var checks: Int?
        /// The newest reply the latest check read; a follow-up waits for a newer one.
        var checkedThrough: UUID?

        init(id: UUID = UUID(), text: String, kind: Kind, checkAfter: String? = nil, state: State = .waiting) {
            self.id = id
            self.text = text
            self.kind = kind
            self.checkAfter = checkAfter
            self.state = state
        }

        private enum CodingKeys: String, CodingKey {
            case id, text, kind, checkAfter, state, checkAt, stepID, note, checkedAt, checks, checkedThrough
        }

        /// Never throws for an object, whatever a newer build added or changed: one unreadable item
        /// must not cost Home its chat or the handoff log.
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func read<T: Decodable>(_ key: CodingKeys) -> T? { (try? container.decodeIfPresent(T.self, forKey: key)) ?? nil }
            id = read(.id) ?? UUID()
            text = read(.text) ?? ""
            kind = read(.kind) ?? .time
            checkAfter = read(.checkAfter)
            state = read(.state) ?? .waiting
            checkAt = read(.checkAt)
            stepID = read(.stepID)
            note = read(.note)
            checkedAt = read(.checkedAt)
            checks = read(.checks)
            checkedThrough = read(.checkedThrough)
        }

        var snapshot: [String: Any] {
            var item: [String: Any] = ["id": id.uuidString, "text": text, "kind": kind.rawValue, "state": state.rawValue]
            item["checkAt"] = checkAt?.timeIntervalSince1970
            item["checkedAt"] = checkedAt?.timeIntervalSince1970
            item["note"] = note
            return item
        }
    }

    // MARK: From Home's block to the handoff

    /// Home's items as the handoff keeps them: trimmed, without empty or repeated ones.
    static func items(from proposals: [Proposal]?) -> [Item]? {
        var seen = Set<String>()
        let items = (proposals ?? []).compactMap { proposal -> Item? in
            let text = oneLine(proposal.text, textLimit)
            guard !text.isEmpty, seen.insert(text.lowercased()).inserted else { return nil }
            let after = proposal.checkAfter?.trimmingCharacters(in: .whitespacesAndNewlines)
            return Item(text: text, kind: proposal.kind, checkAfter: after?.isEmpty == false ? after : nil)
        }
        return items.isEmpty ? nil : Array(items.prefix(maximumItems))
    }

    /// The section of the tab's prompt that names them, or nil without any.
    static func section(_ proposals: [Proposal]) -> String? {
        guard let items = items(from: proposals) else { return nil }
        return sectionLead + "\n" + items.map { "- \($0.text) (waits on \($0.kind.phrase))" }.joined(separator: "\n")
    }

    /// When an item's scheduled check runs: its `checkAfter` (a relative time counts from when the
    /// handoff finished), else a day after it finished; never sooner than a few minutes from now.
    static func checkDate(_ item: Item, finishedAt: Date, now: Date, calendar: Calendar = .current) -> Date {
        let asked = item.checkAfter.flatMap { UpcomingTime.parse($0, now: finishedAt, calendar: calendar) }
        let date = asked ?? finishedAt.addingTimeInterval(defaultDelay)
        return min(max(date, now.addingTimeInterval(minimumDelay)), now.addingTimeInterval(maximumDelay))
    }

    // MARK: Grading one item

    /// What a check of one item decided.
    struct Decision: Equatable {
        var state: State
        var note: String?
    }

    /// One item after a later check: met only on a confirmed verdict, failed only on an observed
    /// failure with its evidence; anything else (missing proof, still waiting, an unsure or
    /// unusable answer) keeps it waiting with the reason.
    static func decision(for verdict: Result<CantripHomeDoneWhen.Verdict, Error>) -> Decision {
        guard case .success(let verdict) = verdict else { return .init(state: .waiting, note: "The check didn't run.") }
        func decision(_ state: State, _ note: String?) -> Decision {
            .init(state: state, note: CantripHomeDoneWhen.note(note, gradedBy: verdict.gradedBy))
        }
        switch CantripHomeDoneWhen.outcome(of: verdict, sendBacks: 0, canSendBack: false) {
        case .met: return decision(.met, nil)
        case .notMet(let missing), .sendBack(let missing):
            return decision(verdict.issue == .failedCheck ? .failed : .waiting, missing)
        case .unchecked(let missing), .waiting(_, let missing): return decision(.waiting, missing)
        }
    }

    /// An item's scheduled check is due or done, it still waits, and a follow-up may grade it again.
    static func awaitsFollowUp(_ item: Item, now: Date) -> Bool {
        guard item.state == .waiting, let checked = item.checkedAt, let scheduled = item.checkAt,
              (item.checks ?? 0) < maximumChecks else { return false }
        return now.timeIntervalSince(max(checked, scheduled)) <= followUpWindow
    }

    // MARK: How a handoff stands

    /// A handoff's finish line as a whole, for counting: a miss on a done-now item is the only
    /// `failed` besides a later proof seen failing; waiting on an install, a scheduled run, the user
    /// or time is its own count; `unchecked` is a check that couldn't decide, and `checkFailed` one
    /// that couldn't run or gave no usable verdict, which says nothing about the work.
    enum Standing: String, CaseIterable {
        case met, failed, waiting, unchecked, checkFailed
    }

    static func standing(_ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting?,
                         later: [Item]?, checkFailed: Bool = false) -> Standing? {
        let later = later ?? []
        switch state {
        case .checking?: return nil
        case .notMet? where waiting == nil: return .failed
        case .unchecked?: return checkFailed ? .checkFailed : .unchecked
        case .notMet?: return .waiting
        case .met?, nil:
            if later.contains(where: { $0.state == .failed }) { return .failed }
            if later.contains(where: { $0.state == .waiting }) { return .waiting }
            return state == nil && later.isEmpty ? nil : .met
        }
    }

    /// What a waiting handoff waits for: the done-now verdict's reason, else its first waiting item's.
    static func waitingKind(_ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting?,
                            later: [Item]?) -> Kind? {
        guard standing(state, waiting: waiting, later: later) == .waiting else { return nil }
        if state == .notMet, let waiting { return Kind(rawValue: waiting.rawValue) }
        return later?.first { $0.state == .waiting }?.kind
    }

    /// The state `cantrip handoffs` and the card snapshot report: the done-now check's own label
    /// until it is met, then what the handoff still waits for (`waitingInstall`, `waitingTime`, …),
    /// `laterFailed`, or `met`.
    static func label(_ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting?,
                      later: [Item]?) -> String? {
        let own = CantripHomeDoneWhen.label(state, waiting: waiting)
        guard state == .met || state == nil, let later, !later.isEmpty else { return own }
        if later.contains(where: { $0.state == .failed }) { return "laterFailed" }
        return later.first { $0.state == .waiting }?.kind.label ?? own ?? State.met.rawValue
    }

    /// "Done now ✓ · waiting on an install": the done-now check and the later proofs in one line, or
    /// nil for a handoff without later proofs.
    static func summary(_ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting?,
                        later: [Item]?) -> String? {
        guard let later, !later.isEmpty, state != .checking else { return nil }
        let now: String
        switch state {
        case .met?: now = "Done now ✓"
        case .notMet?: now = waiting.map { "Done now waits on \(Kind(rawValue: $0.rawValue)?.phrase ?? "you")" } ?? "Done now not met"
        case .unchecked?: now = "Done now not confirmed"
        case .checking?, nil: now = "Done now not checked"
        }
        var kinds: [Kind] = []
        for item in later where item.state == .waiting && !kinds.contains(item.kind) { kinds.append(item.kind) }
        let failed = later.filter { $0.state == .failed }.count
        var parts = [now]
        if failed > 0 { parts.append(failed == 1 ? "a later proof failed" : "\(failed) later proofs failed") }
        if !kinds.isEmpty { parts.append("waiting on " + kinds.map(\.phrase).joined(separator: ", ")) }
        if failed == 0, kinds.isEmpty { parts.append(later.count == 1 ? "later proof met" : "later proofs met") }
        return parts.joined(separator: " · ")
    }

    /// The card's lines about the later proofs: the summary, then each one still open with when
    /// Cantrip checks it (or what its check found).
    static func cardLines(_ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting?,
                          later: [Item]?, clock: (Date) -> String = HomeUpcoming.clock) -> String? {
        guard let summary = summary(state, waiting: waiting, later: later) else { return nil }
        let open = (later ?? []).filter { $0.state != .met }.map { item -> String in
            let status: String
            switch item.state {
            case .failed: status = "failed" + (item.note.map { ": \($0)" } ?? "")
            case .met: status = "met"
            case .waiting:
                if item.checkedAt != nil { status = "not proven yet" + (item.note.map { ": \($0)" } ?? "") }
                else if let at = item.checkAt { status = "Cantrip checks \(clock(at))" }
                else { status = "waiting" }
            }
            return "- \(item.text) (\(status))"
        }
        return ([summary + "."] + open).joined(separator: "\n")
    }

    /// Counts of how handoffs' finish lines stand, with what the waiting ones wait for and how many
    /// done-now checks passed on the first try out of those graded (met or failed).
    struct Stats: Equatable {
        var counts: [Standing: Int] = [:]
        var waitingBy: [Kind: Int] = [:]
        var firstTryPassed = 0
        var graded = 0

        mutating func add(_ state: CantripHomeDoneWhen.State?, waiting: CantripHomeDoneWhen.Waiting?, later: [Item]?,
                          firstTry: Bool, checkFailed: Bool = false) {
            guard let standing = CantripHomeProvedLater.standing(state, waiting: waiting, later: later, checkFailed: checkFailed) else { return }
            counts[standing, default: 0] += 1
            if let kind = waitingKind(state, waiting: waiting, later: later) { waitingBy[kind, default: 0] += 1 }
            // First-try acceptance is about the done-now check alone: met, or really missed.
            guard state == .met || (state == .notMet && waiting == nil) else { return }
            graded += 1
            if state == .met, firstTry { firstTryPassed += 1 }
        }

        var json: [String: Any] {
            var object: [String: Any] = [:]
            for standing in Standing.allCases { object[standing.rawValue] = counts[standing] ?? 0 }
            object["waitingBy"] = Dictionary(uniqueKeysWithValues: Kind.allCases.map { ($0.rawValue, waitingBy[$0] ?? 0) })
            object["firstTry"] = ["passed": firstTryPassed, "graded": graded]
            return object
        }

        /// "4 met · 3 failed · 12 waiting (install 5, …) · 11 unchecked · first try 4 of 7 graded".
        static func line(_ json: [String: Any]) -> String {
            func count(_ key: String) -> Int { json[key] as? Int ?? 0 }
            let by = json["waitingBy"] as? [String: Int] ?? [:]
            let kinds = Kind.allCases.compactMap { kind in (by[kind.rawValue] ?? 0) > 0 ? "\(kind.rawValue) \(by[kind.rawValue] ?? 0)" : nil }
            let first = json["firstTry"] as? [String: Int] ?? [:]
            return "\(count("met")) met · \(count("failed")) failed · \(count("waiting")) waiting"
                + (kinds.isEmpty ? "" : " (\(kinds.joined(separator: ", ")))")
                + " · \(count("unchecked")) unchecked\(count("checkFailed") > 0 ? " · \(count("checkFailed")) check failed" : "") · first try \(first["passed"] ?? 0) of \(first["graded"] ?? 0) graded"
        }
    }

    static func oneLine(_ text: String, _ limit: Int) -> String {
        let line = text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }.joined(separator: " ")
        return line.count > limit ? String(line.prefix(limit - 1)) + "…" : line
    }
}
