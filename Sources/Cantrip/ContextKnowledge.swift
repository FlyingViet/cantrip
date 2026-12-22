import CryptoKit
import Foundation

/// Kept out of the vault's global Markdown/FTS corpus and the skill auto-linker.
/// Each grant opens only its own files. Only the host writes observations.
struct ContextKnowledge {
    private static let lock = NSLock()
    static let writes = DispatchQueue(label: "cantrip.scoped-knowledge", qos: .utility)
    private static let lifetime: TimeInterval = 90 * 86400
    let directory: URL
    let now: Date

    init(vault: String, root: URL = CantripPaths.appSupport("context-history"), now: Date = Date()) {
        directory = root.appendingPathComponent(Self.digest(vault), isDirectory: true)
        self.now = now
    }

    private static func digest(_ value: String) -> String {
        SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    struct Witness: Codable, Equatable {
        let run: UUID
        let tab: UUID
        let date: Date
        let proof: [HarnessProof]
    }

    struct Lesson: Codable {
        var text: String
        var support: [Witness]
    }

    struct Ledger: Codable {
        var lessons = [String: Lesson]()
        var skills = [String: [Witness]]()
        var routes = [String: [Witness]]()
        var corrections: [String: UUID]?
        var history: [Witness]?
        // topic -> independent source identity -> witness (never source text or paths).
        var support = [String: [String: Witness]]()

        mutating func prune(before cutoff: Date, removing runs: Set<UUID> = []) {
            func live(_ witnesses: [Witness]) -> [Witness]? {
                let valid = witnesses.filter { $0.date > cutoff && !runs.contains($0.run) }
                return valid.isEmpty ? nil : valid
            }
            history = live(history ?? [])
            lessons = lessons.compactMapValues { lesson in
                live(lesson.support).map { Lesson(text: lesson.text, support: $0) }
            }
            skills = skills.compactMapValues(live)
            routes = routes.compactMapValues(live)
            support = support.compactMapValues {
                let current = $0.filter { $0.value.date > cutoff && !runs.contains($0.value.run) }
                return current.isEmpty ? nil : current
            }
        }
    }

    private func file(_ scope: String) -> URL {
        directory.appendingPathComponent(Self.digest(scope) + ".json")
    }

    private func load(_ scope: String) throws -> Ledger {
        let url = file(scope)
        var data = try ContextFile.read(Ledger.self, from: url) ?? Ledger()
        data.prune(before: now.addingTimeInterval(-Self.lifetime))
        return data
    }

    private func update(_ scope: String, _ change: (inout Ledger) -> Void) throws {
        var data = try load(scope)
        change(&data)
        try ContextFile.write(data, to: file(scope))
    }

    static func procedure(in text: String) -> (topic: String, text: String)? {
        let matches = text.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("Procedure [") }
        guard matches.count == 1, let line = matches.first, line.count <= 420,
              let end = line.range(of: "]: ") else { return nil }
        let topic = String(line[..<end.lowerBound].dropFirst("Procedure [".count)).lowercased()
        let body = line[end.upperBound...].trimmingCharacters(in: .whitespaces)
        guard SkillsLibrary.isValidName(topic), !body.isEmpty,
              SecretScan.scan(text: String(line), file: "procedure").isEmpty,
              PrivacyDetectors.scan(String(line)).values.allSatisfy({ $0 == 0 }) else { return nil }
        return (topic, body)
    }

    static func usedSkills(in activities: [ToolActivity], permitted: [String]) -> Set<String> {
        struct Input: Decodable { let skill: String }
        return Set(activities.compactMap { activity in
            guard activity.state == .succeeded, activity.toolName.lowercased() == "skill",
                  let input = activity.input,
                  let name = try? JSONDecoder().decode(Input.self, from: Data(input.utf8)).skill,
                  permitted.contains(name) else { return nil }
            return name
        })
    }

    func record(_ grant: ScopedContext.Grant, config: ScopedContext, reply: String, skills: Set<String>,
                witness: Witness, acceptance: HarnessAcceptance) throws {
        guard let key = grant.learningKey else { return }
        let verified = acceptance == .verified && !witness.proof.isEmpty
        let lesson = verified ? Self.procedure(in: try SecretRedaction.persistenceMasker().mask(reply)) : nil
        let identity = grant.storageKey(key, config: config)
        try Self.lock.withLock {
            try update(identity) { ledger in
                ledger.history = Self.add(witness, to: ledger.history ?? [])
                guard verified else { return }
                for name in skills {
                    ledger.skills[name] = Self.add(witness, to: ledger.skills[name] ?? [])
                }

                guard let lesson else { return }
                let old = ledger.lessons[lesson.topic]
                if let latest = old?.support.last, latest.date > witness.date || latest.run == witness.run { return }
                let support = old?.text == lesson.text ? old?.support ?? [] : []
                ledger.lessons[lesson.topic] = Lesson(text: lesson.text, support: Self.add(witness, to: support))
            }
            guard let lesson, !grant.child, let project = grant.project, let domain = project.domain,
                  grant.keys.contains("group:" + domain),
                  let shared = config.layers["group:" + domain]?.reusable?[lesson.topic] else { return }
            let source = Self.digest(config.identity(project.key))
            try update("group:" + domain) { ledger in
                let topic = Self.digest(lesson.topic + "\n" + shared)
                if let prior = ledger.support[topic]?[source], prior.date >= witness.date { return }
                if shared == lesson.text {
                    ledger.support[topic, default: [:]][source] = witness
                } else {
                    ledger.support[topic]?[source] = nil
                }
            }
        }
    }

    /// History is a reference, never a second transcript. Select the authorized run in SQL.
    func history(_ grant: ScopedContext.Grant, config: ScopedContext, store: StateStore,
                 query: String, excluding blocked: Set<UUID>) -> [String] {
        guard let key = grant.learningKey,
              query.range(of: #"(?i)\b(history|previously|previous|earlier|last time|recall|remember|past)\b"#,
                          options: .regularExpression) != nil else { return [] }
        do {
            let references = try Self.lock.withLock { try load(grant.storageKey(key, config: config)).history ?? [] }
            let words = HomeFTS5Retrieval.filteredTerms(query: query).map(\.word)
            var result = [String]()
            for ref in references.reversed() where !blocked.contains(ref.tab) && !store.isWriteBlocked(ref.tab) {
                var body = ""
                store.waitForTranscriptSaves(of: ref.tab)
                try store.database.query("""
                    SELECT substr(text, -1500) FROM messages
                    WHERE session_id = ? AND run_id = ? AND role = 'assistant' ORDER BY ordinal DESC LIMIT 1
                    """, [.text(ref.tab.uuidString), .text(ref.run.uuidString)]) { row in
                    body = StateDatabase.columnText(row, 0)
                }
                guard !store.isWriteBlocked(ref.tab), !body.isEmpty,
                      words.isEmpty || MemoryStore.score(body.lowercased(), terms: words) > 0 else { continue }
                let text = String(SecretRedaction.redact(body).suffix(380))
                guard PrivacyDetectors.scan(text).values.allSatisfy({ $0 == 0 }) else { continue }
                result.append("Earlier reply (not proof): \(text)")
                if result.count >= 2 { break }
            }
            return result
        } catch { Log.write("scoped context: history unavailable"); return [] }
    }

    private static func add(_ witness: Witness, to observations: [Witness]) -> [Witness] {
        guard !observations.contains(where: { $0.run == witness.run }) else { return observations }
        return Array((observations + [witness]).sorted { $0.date < $1.date }.suffix(8))
    }

    func recall(_ grant: ScopedContext.Grant, config: ScopedContext, permitted: [String] = [],
                matching: (String) -> Bool) -> [String] {
        Self.lock.withLock {
            var seen = Set<String>(), result = [String]()
            for key in grant.keys.reversed() {
                do {
                    let ledger = try load(grant.storageKey(key, config: config))
                    for topic in ledger.lessons.keys.sorted() where seen.insert(topic).inserted {
                        guard let lesson = ledger.lessons[topic], matching(topic) || matching(lesson.text) else { continue }
                        result.append("Past procedure [\(topic)]: \(lesson.text)")
                    }
                    for name in permitted where matching(name) && (ledger.skills[name]?.count ?? 0) >= 2 {
                        result.append("Repeated verified skill: \(name). Consider a reusable procedure.")
                    }
                    guard key.hasPrefix("group:"), let reusable = config.layers[key]?.reusable else { continue }
                    let members = Set(config.projects.filter { $0.domain.map { "group:" + $0 } == key }
                        .map { Self.digest(config.identity($0.key)) })
                    for topic in reusable.keys.sorted() where !seen.contains(topic) {
                        guard let body = reusable[topic], matching(topic) || matching(body),
                              let support = ledger.support[Self.digest(topic + "\n" + body)],
                              Set(support.filter { members.contains($0.key) }.values.map(\.run)).count >= 2 else { continue }
                        result.append("Corroborated procedure [\(topic)]: \(body)")
                    }
                } catch { Log.write("scoped context: skipped unreadable knowledge ledger") }
            }
            return result
        }
    }

    func recordRoute(_ kind: String, witness: Witness, acceptance: HarnessAcceptance) throws {
        guard acceptance == .verified, !witness.proof.isEmpty else { return }
        try Self.lock.withLock {
            try update("home-routing") { ledger in
                let key = "\(witness.tab):\(kind)"
                ledger.routes[key] = Self.add(witness, to: ledger.routes[key] ?? [])
            }
        }
    }

    func correct(alias: String, owner: UUID) throws {
        try Self.lock.withLock {
            try update("home-routing") { ledger in
                var corrections = ledger.corrections ?? [:]
                corrections[alias] = owner
                ledger.corrections = corrections
            }
        }
    }

    func routing() -> Ledger {
        do { return try Self.lock.withLock { try load("home-routing") } }
        catch { Log.write("scoped context: route evidence unavailable"); return Ledger() }
    }

    func consolidate(removing runs: Set<UUID> = []) throws {
        try Self.lock.withLock {
            guard FileManager.default.fileExists(atPath: directory.path) else { return }
            guard directory.resolvingSymlinksInPath().path == directory.standardizedFileURL.path else {
                throw CocoaError(.fileReadNoPermission)
            }
            let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            for url in files where url.pathExtension == "json" {
                let attributes = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey])
                guard attributes.isRegularFile == true, attributes.isSymbolicLink != true else { continue }
                guard var data = try ContextFile.read(Ledger.self, from: url) else { continue }
                data.prune(before: now.addingTimeInterval(-Self.lifetime), removing: runs)
                try ContextFile.write(data, to: url)
            }
        }
    }
}
