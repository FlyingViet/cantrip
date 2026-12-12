import CryptoKit
import Darwin
import Foundation

// MARK: - Run Metric & Visual Diff Ledger

enum RunMetricDirection: String, Codable, Equatable, Sendable {
    case higherIsBetter = "higher"
    case lowerIsBetter = "lower"
    case neutral

    /// Infers sensible outcome direction from common benchmark/telemetry metric names.
    static func infer(for key: String) -> RunMetricDirection {
        let k = key.lowercased()
        let lowerTokens = ["ms", "latency", "time", "duration", "ram", "mem", "memory", "mb", "gb", "bytes",
                           "size", "error", "err", "fail", "crash", "cpu", "temp", "watt", "power", "cost", "p95", "p99", "p50", "stall", "jank"]
        if lowerTokens.contains(where: { k.contains($0) }) { return .lowerIsBetter }
        let higherTokens = ["fps", "throughput", "ops", "qps", "rps", "score", "pass", "coverage", "hit", "speedup", "accuracy"]
        if higherTokens.contains(where: { k.contains($0) }) { return .higherIsBetter }
        return .neutral
    }
}

struct RunMetricEntry: Codable, Equatable, Sendable {
    var key: String
    var value: Double
    var unit: String?
    var direction: RunMetricDirection

    /// Parses `key=value`, `key:unit=value`, or `key:higher|lower=value`.
    static func parse(_ spec: String) throws -> RunMetricEntry {
        guard let eq = spec.firstIndex(of: "=") else {
            throw RunLedgerError(400, "Metric “\(spec)” must use key=value format (e.g. fps=60 or p95_ms=14.2).")
        }
        let rawLeft = String(spec[..<eq]).trimmingCharacters(in: .whitespacesAndNewlines)
        let rawVal = String(spec[spec.index(after: eq)...]).trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rawLeft.isEmpty else { throw RunLedgerError(400, "Metric key cannot be empty.") }
        guard let number = Double(rawVal), number.isFinite else {
            throw RunLedgerError(400, "Metric value “\(rawVal)” for “\(rawLeft)” must be a finite number.")
        }
        let parts = rawLeft.split(separator: ":").map(String.init)
        let key = parts[0]
        var unit: String?
        var direction = RunMetricDirection.infer(for: key)
        for token in parts.dropFirst() {
            let lower = token.lowercased()
            if lower == "higher" || lower == "up" { direction = .higherIsBetter }
            else if lower == "lower" || lower == "down" { direction = .lowerIsBetter }
            else if lower == "neutral" { direction = .neutral }
            else if !token.isEmpty { unit = token }
        }
        return RunMetricEntry(key: key, value: number, unit: unit, direction: direction)
    }

    var formattedValue: String {
        let num = value.rounded() == value ? String(Int(value)) : String(format: "%.2f", value)
        return unit.map { "\(num) \($0)" } ?? num
    }
}

struct RunVisualCapture: Codable, Equatable, Sendable {
    var imageID: String
    var label: String
    var attachedAt: Date
}

struct RunLedgerRecord: Codable, Equatable, Identifiable, Sendable {
    var id: String { runID }
    var runID: String
    var label: String?
    var tabID: UUID?
    var metrics: [String: RunMetricEntry]
    var images: [RunVisualCapture]
    var createdAt: Date
    var updatedAt: Date

    var json: [String: Any] {
        var obj: [String: Any] = [
            "runID": runID,
            "metrics": metrics.values.sorted { $0.key < $1.key }.map { m in
                var d: [String: Any] = ["key": m.key, "value": m.value, "direction": m.direction.rawValue, "formatted": m.formattedValue]
                if let u = m.unit { d["unit"] = u }
                return d
            },
            "images": images.map { ["imageID": $0.imageID, "label": $0.label, "attachedAt": $0.attachedAt.timeIntervalSince1970] },
            "createdAt": createdAt.timeIntervalSince1970,
            "updatedAt": updatedAt.timeIntervalSince1970,
        ]
        if let label { obj["label"] = label }
        if let tabID { obj["tabID"] = tabID.uuidString }
        return obj
    }
}

struct RunMetricDiff: Codable, Equatable, Sendable {
    let key: String
    let unit: String?
    let direction: RunMetricDirection
    let before: Double?
    let after: Double?
    let delta: Double?
    let deltaPercent: Double?
    /// "improved", "regressed", or "unchanged"
    let verdict: String
    /// "positive", "negative", or "neutral"
    let tone: String

    var formattedBefore: String { Self.format(before, unit: unit) }
    var formattedAfter: String { Self.format(after, unit: unit) }

    var formattedDelta: String {
        guard let delta else { return "—" }
        let arrow = delta > 0 ? "↑" : (delta < 0 ? "↓" : "→")
        let absVal = abs(delta)
        let num = absVal.rounded() == absVal ? String(Int(absVal)) : String(format: "%.2f", absVal)
        let pctStr = deltaPercent.map { String(format: " (%+.1f%%)", $0) } ?? ""
        return "\(arrow) \(num)\(unit.map { " \($0)" } ?? "")\(pctStr)"
    }

    var verdictLabel: String {
        switch verdict {
        case "improved": return "Improved"
        case "regressed": return "Regressed"
        default: return "No meaningful change"
        }
    }

    private static func format(_ val: Double?, unit: String?) -> String {
        guard let val else { return "—" }
        let num = val.rounded() == val ? String(Int(val)) : String(format: "%.2f", val)
        return unit.map { "\(num) \($0)" } ?? num
    }

    var json: [String: Any] {
        var obj: [String: Any] = [
            "key": key,
            "direction": direction.rawValue,
            "verdict": verdict,
            "verdictLabel": verdictLabel,
            "tone": tone,
            "formattedBefore": formattedBefore,
            "formattedAfter": formattedAfter,
            "formattedDelta": formattedDelta,
        ]
        if let unit { obj["unit"] = unit }
        if let before { obj["before"] = before }
        if let after { obj["after"] = after }
        if let delta { obj["delta"] = delta }
        if let deltaPercent { obj["deltaPercent"] = deltaPercent }
        return obj
    }
}

struct RunVisualDiffPair: Codable, Equatable, Sendable {
    let label: String
    let beforeImageID: String
    let afterImageID: String
    let beforeLabel: String
    let afterLabel: String

    var json: [String: Any] {
        [
            "label": label,
            "beforeImageID": beforeImageID,
            "afterImageID": afterImageID,
            "beforeLabel": beforeLabel,
            "afterLabel": afterLabel,
        ]
    }
}

struct RunComparisonResult: Equatable, Sendable {
    let runA: RunLedgerRecord
    let runB: RunLedgerRecord
    let metrics: [RunMetricDiff]
    let imagePairs: [RunVisualDiffPair]

    var improvedCount: Int { metrics.filter { $0.verdict == "improved" }.count }
    var regressedCount: Int { metrics.filter { $0.verdict == "regressed" }.count }

    /// Produces a verified native `CardDocument` with side-by-side / slider `imageCompare` blocks,
    /// primary KPI strip (3-4 metrics directly under images), and full outcome-aware KPI table.
    func toCardDocument() -> CardDocument {
        let nameA = runA.label ?? runA.runID
        let nameB = runB.label ?? runB.runID
        var blocks: [CardDocument.Block] = []

        var header = CardDocument.Block(type: "header")
        header.title = "Run Diff: \(nameA) → \(nameB)"
        header.subtitle = "\(improvedCount) improved · \(regressedCount) regressed · \(imagePairs.count) visual \(imagePairs.count == 1 ? "pair" : "pairs")"
        header.symbol = "chart.bar.xaxis.ascending"
        blocks.append(header)

        for pair in imagePairs.prefix(4) {
            var cmp = CardDocument.Block(type: "imageCompare")
            cmp.title = pair.label
            cmp.beforeImageID = pair.beforeImageID
            cmp.afterImageID = pair.afterImageID
            cmp.beforeLabel = pair.beforeLabel
            cmp.afterLabel = pair.afterLabel
            cmp.accessibilityLabel = "Visual comparison for \(pair.label): \(pair.beforeLabel) vs \(pair.afterLabel)"
            blocks.append(cmp)
        }

        // Primary 3-4 KPIs directly below the image comparison.
        if !metrics.isEmpty {
            var strip = CardDocument.Block(type: "strip")
            strip.title = "Key Metrics"
            strip.items = metrics.prefix(4).map { diff in
                CardDocument.Item(
                    id: diff.key,
                    label: diff.key,
                    title: diff.key,
                    subtitle: diff.verdictLabel,
                    value: diff.formattedAfter,
                    note: diff.formattedDelta,
                    tone: diff.tone
                )
            }
            blocks.append(strip)

            var table = CardDocument.Block(type: "table")
            table.title = "All KPIs (\(metrics.count))"
            table.columns = [
                .init(title: "Metric", align: "leading"),
                .init(title: nameA, align: "trailing"),
                .init(title: nameB, align: "trailing"),
                .init(title: "Delta", align: "trailing"),
                .init(title: "Outcome", align: "trailing"),
            ]
            table.tableRows = metrics.map { diff in
                CardDocument.TableRow(
                    id: diff.key,
                    cells: [
                        .init(text: diff.key),
                        .init(text: diff.formattedBefore),
                        .init(text: diff.formattedAfter),
                        .init(text: diff.formattedDelta, tone: diff.tone),
                        .init(text: diff.verdictLabel, tone: diff.tone),
                    ]
                )
            }
            blocks.append(table)
        }

        let fallback = ([
            "Run Diff: \(nameA) -> \(nameB)",
            "\(improvedCount) improved, \(regressedCount) regressed, \(imagePairs.count) visual pairs",
        ] + metrics.map { "- \($0.key): \($0.formattedBefore) -> \($0.formattedAfter) (\($0.formattedDelta), \($0.verdictLabel))" })
            .joined(separator: "\n")

        return CardDocument(
            id: "run-diff-\(runA.runID)-\(runB.runID)",
            type: "runDiff",
            style: "panel",
            accessibilityLabel: "Run comparison \(nameA) to \(nameB)",
            source: .init(kind: "records", name: "Run Metric Ledger", updatedAt: Date()),
            fallbackText: fallback,
            blocks: blocks
        )
    }

    var json: [String: Any] {
        var obj: [String: Any] = [
            "ok": true,
            "runA": runA.json,
            "runB": runB.json,
            "improvedCount": improvedCount,
            "regressedCount": regressedCount,
            "metrics": metrics.map(\.json),
            "imagePairs": imagePairs.map(\.json),
        ]
        if let cardData = try? JSONEncoder().encode(toCardDocument()),
           let cardObj = try? JSONSerialization.jsonObject(with: cardData) {
            obj["card"] = cardObj
        }
        return obj
    }
}

struct RunLedgerError: LocalizedError, Equatable {
    let status: Int
    let message: String
    var errorDescription: String? { message }

    init(_ status: Int, _ message: String) {
        self.status = status
        self.message = message
    }
}

// MARK: - Persistent Run Metric & Visual Diff Store

@MainActor
final class RunMetricLedger {
    static let shared = RunMetricLedger()
    static let maxImageBytes = 6 * 1_048_576

    private(set) var runs: [String: RunLedgerRecord] = [:]
    var storageURL: URL = CantripPaths.cache
        .appendingPathComponent("run-ledger", isDirectory: true)
        .appendingPathComponent("runs.json")
    var imagesDirURL: URL = CantripPaths.cache
        .appendingPathComponent("run-ledger", isDirectory: true)
        .appendingPathComponent("images", isDirectory: true)
    var now: () -> Date = Date.init
    weak var manager: SessionManager?

    init() {
        loadFromDisk()
    }

    func attach(manager: SessionManager) {
        self.manager = manager
    }

    func resetForTesting(storageDir: URL) {
        storageURL = storageDir.appendingPathComponent("runs.json")
        imagesDirURL = storageDir.appendingPathComponent("images", isDirectory: true)
        runs = [:]
    }

    func list(limit: Int = 50) -> [RunLedgerRecord] {
        runs.values.sorted { $0.updatedAt > $1.updatedAt }.prefix(limit).map { $0 }
    }

    /// Reads an attached visual capture image by hex ID using `O_NOFOLLOW` + regular-file verification.
    nonisolated func imageData(id: String) -> Data? {
        guard LinkPreviewSecurity.isValidImageID(id) else { return nil }
        let url = CantripPaths.cache
            .appendingPathComponent("run-ledger", isDirectory: true)
            .appendingPathComponent("images", isDirectory: true)
            .appendingPathComponent("\(id).img")
        let fd = open(url.path, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG,
              st.st_size > 0, st.st_size <= Self.maxImageBytes else {
            return nil
        }
        return try? FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd()
    }

    @discardableResult
    func attachArtifacts(
        runID rawRunID: String,
        label: String? = nil,
        tabID: UUID? = nil,
        metrics: [RunMetricEntry] = [],
        imageFiles: [(path: String, label: String)] = []
    ) throws -> RunLedgerRecord {
        let runID = rawRunID.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !runID.isEmpty, runID.count <= 96 else {
            throw RunLedgerError(400, "runID must be 1 to 96 characters.")
        }
        let allowed = CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "._:-"))
        guard runID.unicodeScalars.allSatisfy({ allowed.contains($0) }) else {
            throw RunLedgerError(400, "runID may only contain letters, digits, '.', '_', ':', '-'.")
        }
        let current = now()
        var record = runs[runID] ?? RunLedgerRecord(
            runID: runID, label: nil, tabID: tabID, metrics: [:], images: [], createdAt: current, updatedAt: current
        )
        if let label = label?.trimmingCharacters(in: .whitespacesAndNewlines), !label.isEmpty {
            record.label = String(label.prefix(100))
        }
        if let tabID { record.tabID = tabID }
        for metric in metrics {
            record.metrics[metric.key] = metric
        }
        for img in imageFiles {
            let capture = try storeImageFile(path: img.path, label: img.label, now: current)
            record.images.removeAll { $0.label.caseInsensitiveCompare(capture.label) == .orderedSame }
            record.images.append(capture)
        }
        record.updatedAt = current
        runs[runID] = record
        persist()
        return record
    }

    private func storeImageFile(path: String, label: String, now: Date) throws -> RunVisualCapture {
        let expanded = (path as NSString).expandingTildeInPath
        guard expanded.hasPrefix("/") else {
            throw RunLedgerError(400, "Image path must be an absolute path.")
        }
        let fd = open(expanded, O_RDONLY | O_NOFOLLOW)
        guard fd >= 0 else { throw RunLedgerError(404, "Image file not found or symlink refused: \(path)") }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            throw RunLedgerError(400, "Image path must be a regular file.")
        }
        guard st.st_size > 0, st.st_size <= Self.maxImageBytes else {
            throw RunLedgerError(413, "Image exceeds 6 MiB limit or is empty.")
        }
        let resolved = URL(fileURLWithPath: expanded)
        let rawBytes = try FileHandle(fileDescriptor: fd, closeOnDealloc: false).readToEnd() ?? Data()
        let bytes = CardThumbnail.normalizedJPEG(from: rawBytes) ?? rawBytes
        let imageID = SHA256.hash(data: bytes).prefix(16).map { String(format: "%02x", $0) }.joined()
        try FileManager.default.createDirectory(at: imagesDirURL, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        try bytes.write(to: imagesDirURL.appendingPathComponent("\(imageID).img"), options: .atomic)
        Task { await LinkPreviewStore.shared.storeCachedImage(bytes, id: imageID) }
        let cleanLabel = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return RunVisualCapture(
            imageID: imageID,
            label: cleanLabel.isEmpty ? resolved.lastPathComponent : String(cleanLabel.prefix(80)),
            attachedAt: now
        )
    }

    func compare(runA rawA: String, runB rawB: String) throws -> RunComparisonResult {
        guard let a = runs[rawA] else { throw RunLedgerError(404, "Baseline run “\(rawA)” not found in ledger.") }
        guard let b = runs[rawB] else { throw RunLedgerError(404, "Candidate run “\(rawB)” not found in ledger.") }

        let allKeys = Set(a.metrics.keys).union(b.metrics.keys).sorted()
        var diffs: [RunMetricDiff] = []
        for key in allKeys {
            let ma = a.metrics[key]
            let mb = b.metrics[key]
            let direction = mb?.direction ?? ma?.direction ?? RunMetricDirection.infer(for: key)
            let unit = mb?.unit ?? ma?.unit
            let delta: Double? = (ma != nil && mb != nil) ? (mb!.value - ma!.value) : nil
            let pct: Double? = (ma != nil && mb != nil && abs(ma!.value) > 1e-9)
                ? ((mb!.value - ma!.value) / abs(ma!.value)) * 100.0
                : nil

            let verdict: String
            let tone: String
            if let delta, abs(delta) > 1e-6, (pct == nil || abs(pct!) >= 0.5) {
                switch direction {
                case .higherIsBetter:
                    verdict = delta > 0 ? "improved" : "regressed"
                    tone = delta > 0 ? "positive" : "negative"
                case .lowerIsBetter:
                    verdict = delta < 0 ? "improved" : "regressed"
                    tone = delta < 0 ? "positive" : "negative"
                case .neutral:
                    verdict = "unchanged"
                    tone = "neutral"
                }
            } else {
                verdict = "unchanged"
                tone = "neutral"
            }
            diffs.append(RunMetricDiff(
                key: key, unit: unit, direction: direction,
                before: ma?.value, after: mb?.value, delta: delta, deltaPercent: pct,
                verdict: verdict, tone: tone
            ))
        }

        // Pair before/after visual captures by matching label first, then positional fallback.
        var pairs: [RunVisualDiffPair] = []
        let labelA = a.label ?? a.runID
        let labelB = b.label ?? b.runID
        var usedB = Set<Int>()
        for capA in a.images {
            if let idx = b.images.firstIndex(where: { !usedB.contains(b.images.firstIndex(of: $0) ?? -1) && $0.label.caseInsensitiveCompare(capA.label) == .orderedSame }) {
                usedB.insert(idx)
                pairs.append(RunVisualDiffPair(
                    label: capA.label,
                    beforeImageID: capA.imageID,
                    afterImageID: b.images[idx].imageID,
                    beforeLabel: labelA,
                    afterLabel: labelB
                ))
            }
        }
        if pairs.isEmpty && !a.images.isEmpty && !b.images.isEmpty {
            let count = min(a.images.count, b.images.count)
            for idx in 0..<count {
                pairs.append(RunVisualDiffPair(
                    label: b.images[idx].label,
                    beforeImageID: a.images[idx].imageID,
                    afterImageID: b.images[idx].imageID,
                    beforeLabel: labelA,
                    afterLabel: labelB
                ))
            }
        }

        return RunComparisonResult(runA: a, runB: b, metrics: diffs, imagePairs: pairs)
    }

    func handleCLI(_ request: [String: Any]) -> [String: Any] {
        do {
            switch request["action"] as? String {
            case "attach":
                guard let runID = request["runID"] as? String else {
                    throw RunLedgerError(400, "Provide --run RUN_ID.")
                }
                let rawMetrics = request["metrics"] as? [String] ?? []
                let parsedMetrics = try rawMetrics.map(RunMetricEntry.parse)
                let rawImages = request["images"] as? [[String: String]] ?? []
                let imageFiles = rawImages.compactMap { entry -> (String, String)? in
                    guard let p = entry["path"], !p.isEmpty else { return nil }
                    return (p, entry["label"] ?? "")
                }
                let tabID = (request["tabID"] as? String).flatMap(UUID.init(uuidString:))
                let rec = try attachArtifacts(
                    runID: runID,
                    label: request["label"] as? String,
                    tabID: tabID,
                    metrics: parsedMetrics,
                    imageFiles: imageFiles
                )
                return ["ok": true, "run": rec.json]

            case "compare":
                guard let runA = request["runA"] as? String, let runB = request["runB"] as? String else {
                    throw RunLedgerError(400, "Provide RUN_A and RUN_B.")
                }
                let result = try compare(runA: runA, runB: runB)
                if request["postCard"] as? Bool == true, let manager {
                    let targetTabID = (request["tabID"] as? String).flatMap(UUID.init(uuidString:))
                    let target = targetTabID.flatMap { id in manager.sessions.first { $0.id == id } } ?? manager.homeSession
                    let card = result.toCardDocument()
                    var msg = ChatMessage(role: .assistant, text: card.fallbackText ?? "Run comparison ready.")
                    msg.cards = [card]
                    target.messages.append(msg)
                }
                return result.json

            case "list", nil:
                return ["runs": list().map(\.json)]

            default:
                throw RunLedgerError(400, "Unknown run ledger action.")
            }
        } catch {
            return ["error": error.localizedDescription]
        }
    }

    private func loadFromDisk() {
        guard let data = try? Data(contentsOf: storageURL),
              let list = try? JSONDecoder().decode([RunLedgerRecord].self, from: data) else { return }
        runs = Dictionary(uniqueKeysWithValues: list.map { ($0.runID, $0) })
    }

    private func persist() {
        let dir = storageURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        if let data = try? JSONEncoder().encode(list(limit: 200)) {
            try? data.write(to: storageURL, options: .atomic)
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: storageURL.path)
        }
    }
}

// MARK: - Home Block (`cantrip-run-compare`)

@MainActor
enum CantripHomeRunCompareBlocks {
    private struct Proposal: Decodable {
        let runA: String
        let runB: String
    }

    static var protocolGuidance: String {
        """
        Run metric & visual diff ledger (`cantrip artifact attach`, `cantrip runs compare`, `cantrip-run-compare` block):
        - Tabs record structured KPIs and visual captures with `cantrip artifact attach --run RUN_ID [--label TEXT] [--metric key=value]... [--image /abs/path.png [--image-label NAME]]...`.
        - Compare any two runs with `cantrip runs compare RUN_A RUN_B [--post-card] [--json]`, or emit a `cantrip-run-compare` block `{"runA":"baseline","runB":"candidate"}` in Home to render a native side-by-side before/after image + outcome-aware KPI comparison card.
        """
    }

    static func apply(_ payload: String, session: ChatSession) throws -> String {
        let proposal = try CantripHomeProtocol.decode(Proposal.self, from: payload)
        let comparison = try RunMetricLedger.shared.compare(runA: proposal.runA, runB: proposal.runB)
        let card = comparison.toCardDocument()
        if let idx = session.messages.lastIndex(where: { $0.role == .assistant }) {
            session.messages[idx].cards.append(card)
        } else {
            var msg = ChatMessage(role: .assistant, text: card.fallbackText ?? "Run comparison")
            msg.cards = [card]
            session.messages.append(msg)
        }
        return "Compared **\(proposal.runA)** → **\(proposal.runB)** (\(comparison.improvedCount) improved, \(comparison.regressedCount) regressed, \(comparison.imagePairs.count) visual pairs)."
    }
}
