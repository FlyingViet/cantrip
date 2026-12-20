import SwiftUI
#if canImport(UIKit)
import UIKit
#else
import AppKit
#endif

/// Markdown drawn as one selectable text view, so a selection can run across paragraphs, list
/// items and headings (SwiftUI draws each markdown block as its own `Text`, and a selection
/// stops at the block's edge). Fenced code, image lines and tables are separate segments that
/// callers draw as boxes, previews and grids.
///
/// Keep this file identical in Sources/Cantrip (the Mac panel) and Clients/CantripIOS/Sources
/// (iPhone, iPad, Gateway Mac and the Home window).
enum CantripRichText {
    #if canImport(UIKit)
    typealias PlatformFont = UIFont
    typealias PlatformColor = UIColor
    #else
    typealias PlatformFont = NSFont
    typealias PlatformColor = NSColor
    #endif

    enum Segment: Equatable {
        case prose(String)
        case code(String, language: String)
        /// One markdown image line, e.g. `![Chart](cantrip-preview://…)`.
        case image(String)
        /// A top-level table's lines: header, delimiter row and body rows (`CantripMarkdownTable`).
        case table(String)
    }

    enum Size: Hashable {
        case body
        /// Progress notes and other secondary text.
        case small
    }

    private static let imageLine = try! NSRegularExpression(
        pattern: #"^ {0,3}!\[[^\]\r\n]*\]\((<[^>\r\n]+>|[^()\r\n]+)\)[ \t]*\r?$"#
    )

    private static let tableDelimiter = try! NSRegularExpression(
        pattern: #"^ {0,3}\|?[ \t]*:?-+:?[ \t]*(\|[ \t]*:?-+:?[ \t]*)*\|?[ \t]*\r?$"#
    )
    private static let listOrQuoteStart = try! NSRegularExpression(pattern: #"^ {0,3}([-*+]|\d{1,9}[.)])([ \t]|$)|^ {0,3}>"#)

    /// A table row's cells: split at pipes that aren't escaped, without the outer pipes.
    static func tableCells(_ line: String) -> [String] {
        var text = line.trimmingCharacters(in: .whitespaces)
        if text.hasPrefix("|") { text.removeFirst() }
        if text.hasSuffix("|"), !text.hasSuffix("\\|") { text.removeLast() }
        var cells: [String] = []
        var cell = ""
        var escaped = false
        for character in text {
            if character == "|", !escaped {
                cells.append(cell.trimmingCharacters(in: .whitespaces))
                cell = ""
            } else {
                cell.append(character)
            }
            escaped = character == "\\" && !escaped
        }
        cells.append(cell.trimmingCharacters(in: .whitespaces))
        return cells
    }

    private static func matches(_ regex: NSRegularExpression, _ line: String) -> Bool {
        regex.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil
    }

    /// Returns `true` when a fenced code block's info string identifies a Cantrip protocol or
    /// smart-card payload (`cantrip-*`, `card`, `places`, `weather`, `watch`, `overlay`, etc.)
    /// that is meant to be parsed by the host rather than shown as raw JSON in a chat bubble.
    static func isHiddenProtocolFenceInfo(_ info: String) -> Bool {
        var remaining = Substring(info.trimmingCharacters(in: .whitespacesAndNewlines))
        func nextToken() -> String {
            remaining = remaining.drop { $0 == " " || $0 == "\t" }
            let token = remaining.prefix { $0 != " " && $0 != "\t" && $0 != "{" }
            remaining = remaining.dropFirst(token.count)
            return String(token)
        }
        var tag = nextToken()
            .lowercased()
            .trimmingCharacters(in: CharacterSet(charactersIn: ":`~ "))
            .replacingOccurrences(of: "_", with: "-")
        if tag == "json" {
            tag = nextToken()
                .lowercased()
                .trimmingCharacters(in: CharacterSet(charactersIn: ":`~ "))
                .replacingOccurrences(of: "_", with: "-")
        }
        guard !tag.isEmpty else { return false }
        if tag == "cantrip" || tag.hasPrefix("cantrip-") { return true }
        switch tag {
        case "card", "places", "weather", "watch", "watch-surface", "overlay", "shared-context":
            return true
        default:
            return false
        }
    }

    private static func isPendingProtocolFenceInfo(_ info: String) -> Bool {
        let normalized = info
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .lowercased()
            .replacingOccurrences(of: "_", with: "-")
        if normalized.isEmpty { return true }
        var tag = Substring(normalized)
        if "json".hasPrefix(normalized) { return true }
        if tag.hasPrefix("json") {
            let afterJSON = tag.dropFirst(4)
            if let first = afterJSON.first, first == " " || first == "\t" {
                tag = afterJSON.drop { $0 == " " || $0 == "\t" }
                if tag.isEmpty { return true }
            }
        }
        let prefixes = ["cantrip", "places", "weather", "card", "watch", "overlay", "shared-context"]
        return prefixes.contains { $0.hasPrefix(tag) || tag.hasPrefix($0) }
    }

    /// True if `markdown` contains any fenced Cantrip protocol or smart-card block (closed or unclosed).
    static func containsHiddenProtocolFence(_ markdown: String) -> Bool {
        guard markdown.contains("```") || markdown.contains("~~~") else { return false }
        var inNormalFence: (mark: Character, count: Int)?
        for rawLine in markdown.split(separator: "\n", omittingEmptySubsequences: false) {
            let trimmed = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = inNormalFence {
                if trimmed.prefix(while: { $0 == open.mark }).count >= open.count,
                   trimmed.allSatisfy({ $0 == open.mark }) {
                    inNormalFence = nil
                }
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                let count = trimmed.prefix(while: { $0 == first }).count
                let info = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
                if count >= 3, !(first == "`" && info.contains("`")) {
                    if isHiddenProtocolFenceInfo(info) { return true }
                    inNormalFence = (first, count)
                }
            }
        }
        return false
    }

    /// Strips fenced Cantrip protocol (`cantrip-*`) and smart-card (`card`, `places`, `weather`,
    /// `watch`, `overlay`, `shared-context`) blocks — including unclosed trailing blocks while
    /// streaming — without touching ordinary user code fences (`swift`, `json`, `bash`, etc.).
    static func strippingHiddenProtocolFences(_ markdown: String, streaming: Bool = false) -> String {
        let hasTrailingFenceStart = streaming && (markdown.hasSuffix("`") || markdown.hasSuffix("~"))
        guard markdown.contains("```") || markdown.contains("~~~") || hasTrailingFenceStart else { return markdown }
        let lines = markdown.components(separatedBy: "\n")
        var kept: [String] = []
        kept.reserveCapacity(lines.count)
        var openFence: (mark: Character, count: Int, hidden: Bool)?
        var modified = false

        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if let open = openFence {
                let closes = trimmed.prefix(while: { $0 == open.mark }).count >= open.count
                    && trimmed.allSatisfy { $0 == open.mark }
                if !open.hidden {
                    kept.append(line)
                }
                if closes {
                    openFence = nil
                }
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                let count = trimmed.prefix(while: { $0 == first }).count
                let info = String(trimmed.dropFirst(count)).trimmingCharacters(in: .whitespaces)
                if streaming, index == lines.count - 1, count >= 1, count < 3, info.isEmpty {
                    // Hold back a 1- or 2-char opening fence on its own trailing line while
                    // streaming so a hidden protocol block never flashes a stray dot and bounces 1 line.
                    modified = true
                    continue
                }
                if count >= 3, !(first == "`" && info.contains("`")) {
                    if isHiddenProtocolFenceInfo(info) {
                        openFence = (first, count, true)
                        modified = true
                        continue
                    }
                    if streaming, index == lines.count - 1, isPendingProtocolFenceInfo(info) {
                        modified = true
                        continue
                    }
                    openFence = (first, count, false)
                    kept.append(line)
                    continue
                }
            }
            kept.append(line)
        }
        guard modified else { return markdown }
        return kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// `markdown` cut into prose, top-level code fences, image lines and tables, in order. Fences
    /// and tables inside a list item or quote stay in the prose so the list keeps its numbering.
    static func segments(_ markdown: String) -> [Segment] {
        var segments: [Segment] = []
        var prose: [String] = []
        var fence: (mark: Character, count: Int, language: String, lines: [String], separate: Bool)?
        // Inside a list item or quote, until a blank line ends it.
        var nested = false
        func flushProse() {
            let text = prose.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { segments.append(.prose(text)) }
            prose = []
        }
        let lines = markdown.components(separatedBy: "\n")
        var index = 0
        while index < lines.count {
            let line = lines[index]
            index += 1
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                let closes = trimmed.prefix(while: { $0 == open.mark }).count >= open.count
                    && trimmed.allSatisfy { $0 == open.mark }
                if open.separate {
                    if closes {
                        segments.append(.code(open.lines.joined(separator: "\n"), language: open.language))
                        fence = nil
                    } else {
                        fence?.lines.append(line)
                    }
                } else {
                    prose.append(line)
                    if closes { fence = nil }
                }
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                let count = trimmed.prefix(while: { $0 == first }).count
                let info = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
                if count >= 3, !(first == "`" && info.contains("`")) {
                    let separate = line.prefix(while: { $0 == " " }).count < 2
                    if separate { flushProse() } else { prose.append(line) }
                    let language = info.split(separator: " ").first.map(String.init) ?? ""
                    fence = (first, count, language, [], separate)
                    continue
                }
            }
            if line.contains("!["),
               imageLine.firstMatch(in: line, range: NSRange(location: 0, length: (line as NSString).length)) != nil {
                flushProse()
                segments.append(.image(trimmed))
                continue
            }
            let indent = line.prefix(while: { $0 == " " }).count
            if trimmed.isEmpty {
                nested = false
            } else if indent >= 2 || matches(listOrQuoteStart, line) {
                nested = true
            }
            if !nested, trimmed.contains("|"), index < lines.count, lines[index].contains("|"),
               matches(tableDelimiter, lines[index]), tableCells(line).count == tableCells(lines[index]).count {
                flushProse()
                var table = [line, lines[index]]
                index += 1
                while index < lines.count, lines[index].contains("|"),
                      !lines[index].trimmingCharacters(in: .whitespaces).isEmpty {
                    table.append(lines[index])
                    index += 1
                }
                segments.append(.table(table.joined(separator: "\n")))
                continue
            }
            prose.append(line)
        }
        if let open = fence, open.separate {
            // Still streaming: the fence hasn't closed yet.
            segments.append(.code(open.lines.joined(separator: "\n"), language: open.language))
        }
        flushProse()
        return segments
    }

    /// Like `segments(_:)`, splitting very large prose runs (for example, long-running multi-step
    /// progress logs) into stable chunks at top-level blank-line boundaries outside lists, quotes,
    /// and code fences. Normal replies (`<= maxProseBytes`) stay one selectable view, while huge
    /// streaming replies keep prefix chunks byte-identical so only the tail re-parses and re-lays out.
    static func displaySegments(_ markdown: String, maxProseBytes: Int = 8_192, messageID: String? = nil) -> [Segment] {
        let key = SegmentCacheKey(markdown: markdown, maxProseBytes: maxProseBytes, messageID: messageID)
        if let hit = segmentLRU.get(key), hit.source == markdown {
            return hit.value
        }
        let result = computeDisplaySegments(markdown, maxProseBytes: maxProseBytes)
        segmentLRU.set(
            CachedEntry(source: markdown, value: result),
            forKey: key,
            cost: max(64, markdown.utf8.count * 2)
        )
        return result
    }

    static func cachedDisplaySegments(_ markdown: String, maxProseBytes: Int = 8_192, messageID: String? = nil) -> [Segment]? {
        let key = SegmentCacheKey(markdown: markdown, maxProseBytes: maxProseBytes, messageID: messageID)
        guard let hit = segmentLRU.get(key), hit.source == markdown else { return nil }
        return hit.value
    }

    static func prepareDisplaySegments(_ markdown: String, maxProseBytes: Int = 8_192, messageID: String? = nil) async -> [Segment] {
        if let hit = cachedDisplaySegments(markdown, maxProseBytes: maxProseBytes, messageID: messageID) {
            return hit
        }
        return await Task.detached(priority: .userInitiated) {
            displaySegments(markdown, maxProseBytes: maxProseBytes, messageID: messageID)
        }.value
    }

    private static func computeDisplaySegments(_ markdown: String, maxProseBytes: Int) -> [Segment] {
        let raw = segments(markdown)
        guard maxProseBytes > 0 else { return raw }
        var out: [Segment] = []
        out.reserveCapacity(raw.count)
        for segment in raw {
            guard case .prose(let prose) = segment, prose.utf8.count > maxProseBytes else {
                out.append(segment)
                continue
            }
            out.append(contentsOf: splitLargeProse(prose, maxBytes: maxProseBytes).map(Segment.prose))
        }
        return out
    }

    private static let orderedListStart = try! NSRegularExpression(pattern: #"^ {0,3}\d{1,9}[.)]([ \t]|$)"#)
    private static let atxHeadingStart = try! NSRegularExpression(pattern: #"^ {0,3}#{1,6}[ \t]+\S"#)

    private static func splitLargeProse(_ prose: String, maxBytes: Int) -> [String] {
        // Group prose into top-level blocks separated by blank lines, keeping code fences and
        // ordered lists intact so numbered lists never reset across chunks, while allowing
        // top-level bulleted progress logs to split cleanly.
        let lines = prose.components(separatedBy: "\n")
        var blocks: [String] = []
        var currentLines: [String] = []
        var fence: (mark: Character, count: Int)?
        var inOrderedList = false

        func flushBlock() {
            let text = currentLines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { blocks.append(text) }
            currentLines.removeAll(keepingCapacity: true)
        }

        var index = 0
        while index < lines.count {
            let line = lines[index]
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let open = fence {
                currentLines.append(line)
                let closes = trimmed.prefix(while: { $0 == open.mark }).count >= open.count
                    && trimmed.allSatisfy { $0 == open.mark }
                if closes { fence = nil }
                index += 1
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                let count = trimmed.prefix(while: { $0 == first }).count
                let info = trimmed.dropFirst(count).trimmingCharacters(in: .whitespaces)
                if count >= 3, !(first == "`" && info.contains("`")) {
                    fence = (first, count)
                    currentLines.append(line)
                    index += 1
                    continue
                }
            }
            if trimmed.isEmpty {
                // Peek past consecutive blank lines to see if an ordered list or indented continuation follows.
                var next = index + 1
                while next < lines.count && lines[next].trimmingCharacters(in: .whitespaces).isEmpty {
                    next += 1
                }
                let continuesBlock: Bool = if next < lines.count {
                    lines[next].prefix(while: { $0 == " " }).count >= 2
                        || (inOrderedList && matches(orderedListStart, lines[next]))
                } else {
                    false
                }
                if continuesBlock {
                    currentLines.append(line)
                } else {
                    flushBlock()
                    inOrderedList = false
                }
                index += 1
                continue
            }
            if matches(orderedListStart, line) {
                inOrderedList = true
            }
            currentLines.append(line)
            index += 1
        }
        flushBlock()
        guard blocks.count > 1 else { return [prose] }

        // Glue ATX heading blocks to their immediately following block so headings are never
        // orphaned at the bottom of a chunk.
        var glued: [String] = []
        glued.reserveCapacity(blocks.count)
        var b = 0
        while b < blocks.count {
            let block = blocks[b]
            if !block.contains("\n"), matches(atxHeadingStart, block), b + 1 < blocks.count {
                glued.append(block + "\n\n" + blocks[b + 1])
                b += 2
            } else {
                glued.append(block)
                b += 1
            }
        }
        guard glued.count > 1 else { return [prose] }

        var chunks: [String] = []
        var chunkBlocks: [String] = []
        var chunkBytes = 0
        for block in glued {
            let bytes = block.utf8.count
            if !chunkBlocks.isEmpty && chunkBytes + 2 + bytes > maxBytes {
                chunks.append(chunkBlocks.joined(separator: "\n\n"))
                chunkBlocks.removeAll(keepingCapacity: true)
                chunkBytes = 0
            }
            chunkBlocks.append(block)
            chunkBytes += (chunkBlocks.count == 1 ? bytes : 2 + bytes)
        }
        if !chunkBlocks.isEmpty {
            chunks.append(chunkBlocks.joined(separator: "\n\n"))
        }
        return chunks
    }

    // MARK: - Attributed text & Bounded Off-Main-Thread Markdown Cache

    struct Style: Hashable, Sendable {
        var size: CGFloat
        var secondary = false

        var key: String { "\(size)|\(secondary)" }
    }

    /// Key for cached pre-parsed Markdown artifacts (`NSAttributedString`, `Table`), incorporating
    /// message ID, UTF-8 byte length, 64-bit content hash, font scale, secondary tone, and color scheme.
    struct CacheKey: Hashable, Sendable {
        let messageID: String
        let byteLength: Int
        let contentHash: UInt64
        let fontSizeTenths: Int
        let secondary: Bool
        let isDark: Bool

        init(markdown: String, style: Style, isDark: Bool = false, messageID: String? = nil) {
            self.messageID = messageID ?? ""
            self.byteLength = markdown.utf8.count
            self.contentHash = CantripRichText.contentHash(markdown)
            self.fontSizeTenths = Int((style.size * 10).rounded())
            self.secondary = style.secondary
            self.isDark = isDark
        }
    }

    struct SegmentCacheKey: Hashable, Sendable {
        let messageID: String
        let byteLength: Int
        let contentHash: UInt64
        let maxProseBytes: Int

        init(markdown: String, maxProseBytes: Int, messageID: String? = nil) {
            self.messageID = messageID ?? ""
            self.byteLength = markdown.utf8.count
            self.contentHash = CantripRichText.contentHash(markdown)
            self.maxProseBytes = maxProseBytes
        }
    }

    struct CacheStats: Equatable, Sendable {
        let attributedEntries: Int
        let attributedBytes: Int
        let segmentEntries: Int
        let tableEntries: Int
    }

    /// Prose chunks at or above this byte threshold parse off the main thread on cache miss so
    /// scrolling long conversations never hitches SwiftUI `body` evaluation.
    static let asyncParseThresholdBytes = 512

    /// Fast deterministic 64-bit FNV-1a hash of UTF-8 bytes so multi-KB strings are never copied
    /// as cache dictionary keys.
    static func contentHash(_ text: String) -> UInt64 {
        var hash: UInt64 = 14_695_981_039_346_656_037
        for byte in text.utf8 {
            hash ^= UInt64(byte)
            hash &*= 1_099_511_628_211
        }
        return hash
    }

    private struct CachedEntry<Value>: @unchecked Sendable {
        let source: String
        let value: Value
    }

    /// Thread-safe O(1) doubly-linked bounded LRU cache enforcing both entry-count and byte budgets.
    final class BoundedLRU<Key: Hashable, Value>: @unchecked Sendable {
        private final class Node {
            let key: Key
            var value: Value
            var cost: Int
            var prev: Node?
            var next: Node?

            init(key: Key, value: Value, cost: Int) {
                self.key = key
                self.value = value
                self.cost = cost
            }
        }

        private let lock = NSLock()
        private let maxEntries: Int
        private let maxBytes: Int
        private var map: [Key: Node] = [:]
        private var head: Node?
        private var tail: Node?
        private var totalBytes = 0

        init(maxEntries: Int, maxBytes: Int) {
            self.maxEntries = max(1, maxEntries)
            self.maxBytes = max(1, maxBytes)
        }

        var count: Int {
            lock.lock()
            defer { lock.unlock() }
            return map.count
        }

        var bytes: Int {
            lock.lock()
            defer { lock.unlock() }
            return totalBytes
        }

        func get(_ key: Key) -> Value? {
            lock.lock()
            defer { lock.unlock() }
            guard let node = map[key] else { return nil }
            moveToHead(node)
            return node.value
        }

        func set(_ value: Value, forKey key: Key, cost: Int) {
            let clampedCost = max(1, cost)
            lock.lock()
            defer { lock.unlock() }
            if let existing = map[key] {
                totalBytes -= existing.cost
                existing.value = value
                existing.cost = clampedCost
                totalBytes += clampedCost
                moveToHead(existing)
            } else {
                let node = Node(key: key, value: value, cost: clampedCost)
                map[key] = node
                totalBytes += clampedCost
                insertAtHead(node)
            }
            evictIfNeeded()
        }

        func removeAll() {
            lock.lock()
            defer { lock.unlock() }
            map.removeAll(keepingCapacity: false)
            head = nil
            tail = nil
            totalBytes = 0
        }

        private func insertAtHead(_ node: Node) {
            node.prev = nil
            node.next = head
            head?.prev = node
            head = node
            if tail == nil { tail = node }
        }

        private func moveToHead(_ node: Node) {
            guard head !== node else { return }
            node.prev?.next = node.next
            node.next?.prev = node.prev
            if tail === node { tail = node.prev }
            node.prev = nil
            node.next = head
            head?.prev = node
            head = node
        }

        private func evictIfNeeded() {
            while map.count > maxEntries || (map.count > 1 && totalBytes > maxBytes) {
                guard let victim = tail else { break }
                map.removeValue(forKey: victim.key)
                totalBytes = max(0, totalBytes - victim.cost)
                tail = victim.prev
                tail?.next = nil
                if head === victim { head = nil }
                victim.prev = nil
                victim.next = nil
            }
        }
    }

    private struct SendableAttributed: @unchecked Sendable {
        let value: NSAttributedString
    }

    private struct SendableTable: @unchecked Sendable {
        let value: Table?
    }

    private struct PrefixKey: Hashable {
        let messageID: String
        let style: Style
        let isDark: Bool
    }

    private static let attributedLRU = BoundedLRU<CacheKey, CachedEntry<NSAttributedString>>(
        maxEntries: 400,
        maxBytes: 12 * 1024 * 1024
    )
    private static let prefixLRU = BoundedLRU<PrefixKey, CachedEntry<NSAttributedString>>(
        maxEntries: 64,
        maxBytes: 2 * 1024 * 1024
    )
    private static let segmentLRU = BoundedLRU<SegmentCacheKey, CachedEntry<[Segment]>>(
        maxEntries: 320,
        maxBytes: 8 * 1024 * 1024
    )
    private static let tableLRU = BoundedLRU<CacheKey, CachedEntry<Table>>(
        maxEntries: 120,
        maxBytes: 4 * 1024 * 1024
    )
    private static let inFlightLock = NSLock()
    private static var inFlightAttributed: [CacheKey: Task<SendableAttributed, Never>] = [:]
    private static var inFlightTables: [CacheKey: Task<SendableTable, Never>] = [:]
    private static var prewarmTask: Task<Void, Never>?

    static func clearCaches() {
        attributedLRU.removeAll()
        prefixLRU.removeAll()
        segmentLRU.removeAll()
        tableLRU.removeAll()
        inFlightLock.lock()
        let tasks = Array(inFlightAttributed.values)
        let tableTasks = Array(inFlightTables.values)
        inFlightAttributed.removeAll()
        inFlightTables.removeAll()
        let currentPrewarm = prewarmTask
        prewarmTask = nil
        inFlightLock.unlock()
        tasks.forEach { $0.cancel() }
        tableTasks.forEach { $0.cancel() }
        currentPrewarm?.cancel()
    }

    static func cacheStats() -> CacheStats {
        CacheStats(
            attributedEntries: attributedLRU.count,
            attributedBytes: attributedLRU.bytes,
            segmentEntries: segmentLRU.count,
            tableEntries: tableLRU.count
        )
    }

    /// O(1) non-blocking cache lookup without performing synchronous Markdown parsing on the main thread.
    static func cachedAttributed(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String? = nil
    ) -> NSAttributedString? {
        let key = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
        if let hit = attributedLRU.get(key), hit.source == markdown {
            return hit.value
        }
        if messageID != nil {
            let sharedKey = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: nil)
            if let hit = attributedLRU.get(sharedKey), hit.source == markdown {
                return hit.value
            }
        }
        return nil
    }

    /// Returns the most recently rendered rich Markdown prefix for a streaming message ID so
    /// incoming SSE chunks never fall back to synchronous main-thread parsing or `plainFallback`
    /// even if SwiftUI cancels `.task(id:)` mid-stream.
    static func cachedPrefixAttributed(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String?
    ) -> (source: String, value: NSAttributedString)? {
        guard let messageID, !messageID.isEmpty else { return nil }
        let pKey = PrefixKey(messageID: messageID, style: style, isDark: isDark)
        guard let hit = prefixLRU.get(pKey),
              !hit.source.isEmpty,
              markdown.count >= hit.source.count,
              markdown.hasPrefix(hit.source) else {
            return nil
        }
        return (hit.source, hit.value)
    }

    /// Lightweight plain-styled fallback drawn for frame 0 while a large uncached Markdown chunk
    /// parses asynchronously off the main thread.
    static func plainFallback(_ markdown: String, style: Style) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.size * 0.15
        return NSAttributedString(string: markdown, attributes: [
            .font: PlatformFont.systemFont(ofSize: style.size),
            .foregroundColor: style.secondary ? secondaryColor : labelColor,
            .paragraphStyle: paragraph,
        ])
    }

    /// Appends newly streamed unparsed tail tokens onto an already-rendered rich Markdown prefix
    /// so live streaming never reverts past-512-byte messages to `plainFallback` or bounces height.
    static func appendingPlainTail(
        _ tail: String,
        to prefix: NSAttributedString,
        style: Style
    ) -> NSAttributedString {
        guard !tail.isEmpty else { return prefix }
        let combined = NSMutableAttributedString(attributedString: prefix)
        combined.append(plainFallback(tail, style: style))
        return combined
    }

    /// `markdown` (prose only; see `segments`) as attributed text: headings, emphasis, inline
    /// code, links, lists with hanging indents, quotes, and tables nested in a list or quote as
    /// tab-aligned columns.
    static func attributed(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String? = nil
    ) -> NSAttributedString {
        let key = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
        if let hit = attributedLRU.get(key), hit.source == markdown { return hit.value }
        let result = render(markdown, style: style)
        let cost = max(128, markdown.utf8.count * 4 + result.length * 4)
        let entry = CachedEntry(source: markdown, value: result)
        attributedLRU.set(entry, forKey: key, cost: cost)
        if let messageID, !messageID.isEmpty {
            prefixLRU.set(entry, forKey: PrefixKey(messageID: messageID, style: style, isDark: isDark), cost: cost)
        }
        return result
    }

    /// Parses `markdown` off the main thread (deduplicated per `CacheKey`) and populates the
    /// bounded LRU cache so SwiftUI `body` evaluation renders pre-parsed `NSAttributedString`s
    /// without main-thread hitches.
    static func prepareAttributed(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String? = nil
    ) async -> NSAttributedString {
        if let hit = cachedAttributed(markdown, style: style, isDark: isDark, messageID: messageID) {
            return hit
        }
        let key = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
        let task: Task<SendableAttributed, Never> = inFlightLock.withLock {
            if let existing = inFlightAttributed[key] { return existing }
            let created = Task.detached(priority: .userInitiated) {
                let rendered = attributed(markdown, style: style, isDark: isDark, messageID: messageID)
                inFlightLock.withLock {
                    inFlightAttributed.removeValue(forKey: key)
                }
                return SendableAttributed(value: rendered)
            }
            inFlightAttributed[key] = created
            return created
        }
        return await task.value.value
    }

    /// Pre-parses a full message's segments, prose chunks, and tables off the main thread.
    @discardableResult
    static func prepareMessage(
        _ markdown: String,
        messageID: String?,
        style: Style,
        tableStyle: Style? = nil,
        isDark: Bool = false
    ) async -> [Segment] {
        await Task.detached(priority: .utility) {
            let segs = displaySegments(markdown, messageID: messageID)
            let resolvedTableStyle = tableStyle ?? style
            for segment in segs {
                if Task.isCancelled { break }
                switch segment {
                case .prose(let prose):
                    _ = attributed(prose, style: style, isDark: isDark, messageID: messageID)
                case .table(let tbl):
                    _ = table(tbl, style: resolvedTableStyle, isDark: isDark, messageID: messageID)
                case .code, .image:
                    break
                }
            }
            return segs
        }.value
    }

    /// Pre-warms recent assistant messages in a transcript off the main thread (coalesced; latest
    /// call cancels any stale prewarm pass) so scrolling long conversations stays hitch-free.
    static func prewarmTranscript(
        _ messages: [(id: String, text: String)],
        style: Style,
        tableStyle: Style? = nil,
        isDark: Bool = false,
        limit: Int = 24
    ) {
        let targets = Array(messages.suffix(max(1, limit)).filter { !$0.text.isEmpty })
        guard !targets.isEmpty else { return }
        let resolvedTableStyle = tableStyle ?? style
        let next = Task.detached(priority: .utility) {
            // Warm newest-first so visible tail messages hit cache immediately.
            for item in targets.reversed() {
                if Task.isCancelled { return }
                let segs = displaySegments(item.text, messageID: item.id)
                for segment in segs {
                    if Task.isCancelled { return }
                    switch segment {
                    case .prose(let prose):
                        if cachedAttributed(prose, style: style, isDark: isDark, messageID: item.id) == nil {
                            _ = attributed(prose, style: style, isDark: isDark, messageID: item.id)
                        }
                    case .table(let tbl):
                        if cachedTable(tbl, style: resolvedTableStyle, isDark: isDark, messageID: item.id) == nil {
                            _ = table(tbl, style: resolvedTableStyle, isDark: isDark, messageID: item.id)
                        }
                    case .code, .image:
                        break
                    }
                }
            }
        }
        inFlightLock.withLock {
            prewarmTask?.cancel()
            prewarmTask = next
        }
    }

    /// Pre-parses an incoming page of older messages off the main thread before it is spliced into
    /// the transcript, warming newest-first (the exact rows closest to the reader's viewport) within
    /// a bounded byte budget so prepends stay hitch-free without delaying the splice.
    static func prewarmMessages(
        _ messages: [(id: String, text: String)],
        style: Style,
        tableStyle: Style? = nil,
        isDark: Bool = false,
        maxCount: Int = 20,
        maxTotalBytes: Int = 96_000
    ) async {
        let nonEmpty = messages.filter { !$0.text.isEmpty }
        guard !nonEmpty.isEmpty else { return }
        let resolvedTableStyle = tableStyle ?? style
        var immediate: [(id: String, text: String)] = []
        var deferred: [(id: String, text: String)] = []
        var totalBytes = 0
        for item in nonEmpty.reversed() {
            let bytes = item.text.utf8.count
            if immediate.count < maxCount && (immediate.isEmpty || totalBytes + bytes <= maxTotalBytes) {
                immediate.append(item)
                totalBytes += bytes
            } else {
                deferred.append(item)
            }
        }
        await Task.detached(priority: .userInitiated) {
            for item in immediate {
                if Task.isCancelled { return }
                let segs = displaySegments(item.text, messageID: item.id)
                for segment in segs {
                    if Task.isCancelled { return }
                    switch segment {
                    case .prose(let prose):
                        if cachedAttributed(prose, style: style, isDark: isDark, messageID: item.id) == nil {
                            _ = attributed(prose, style: style, isDark: isDark, messageID: item.id)
                        }
                    case .table(let tbl):
                        if cachedTable(tbl, style: resolvedTableStyle, isDark: isDark, messageID: item.id) == nil {
                            _ = table(tbl, style: resolvedTableStyle, isDark: isDark, messageID: item.id)
                        }
                    case .code, .image:
                        break
                    }
                }
            }
        }.value
        if !deferred.isEmpty {
            prewarmTranscript(
                Array(deferred.reversed()),
                style: style,
                tableStyle: resolvedTableStyle,
                isDark: isDark,
                limit: deferred.count
            )
        }
    }

    @MainActor
    static var currentAppearanceIsDark: Bool {
        #if canImport(UIKit)
        return UITraitCollection.current.userInterfaceStyle == .dark
        #else
        return NSApp?.effectiveAppearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua
        #endif
    }

    @MainActor
    static var currentBodyPointSize: CGFloat {
        #if canImport(UIKit)
        return UIFont.preferredFont(forTextStyle: .body).pointSize
        #else
        return NSFont.preferredFont(forTextStyle: .body).pointSize
        #endif
    }

    @MainActor
    static var currentTablePointSize: CGFloat {
        #if canImport(UIKit)
        return UIFont.preferredFont(forTextStyle: .subheadline).pointSize
        #else
        return NSFont.preferredFont(forTextStyle: .body).pointSize
        #endif
    }

    /// A code fence's text: monospaced, wrapping, no markdown.
    static func attributedCode(_ code: String, style: Style) -> NSAttributedString {
        let paragraph = NSMutableParagraphStyle()
        paragraph.lineSpacing = style.size * 0.12
        return NSAttributedString(string: code, attributes: [
            .font: PlatformFont.monospacedSystemFont(ofSize: style.size * 0.85, weight: .regular),
            .foregroundColor: style.secondary ? secondaryColor : labelColor,
            .paragraphStyle: paragraph,
        ])
    }

    private final class Block {
        let identity: Int
        /// Innermost first, as `PresentationIntent` lists them.
        let components: [PresentationIntent.IntentType]
        let content = NSMutableAttributedString()

        init(identity: Int, components: [PresentationIntent.IntentType]) {
            self.identity = identity
            self.components = components
        }

        var headerLevel: Int? {
            for component in components { if case .header(let level) = component.kind { return level } }
            return nil
        }
        var isCode: Bool { components.contains { if case .codeBlock = $0.kind { return true }; return false } }
        var isRule: Bool { components.contains { $0.kind == .thematicBreak } }
        var quoteDepth: Int { components.filter { $0.kind == .blockQuote }.count }
        /// List items around this block, innermost first.
        var listItems: [PresentationIntent.IntentType] {
            components.filter { if case .listItem = $0.kind { return true }; return false }
        }
        var outerList: Int? {
            components.last { $0.kind == .orderedList || $0.kind == .unorderedList }?.identity
        }
        var table: PresentationIntent.IntentType? {
            components.first { if case .table = $0.kind { return true }; return false }
        }
        var row: PresentationIntent.IntentType? {
            components.first {
                if case .tableRow = $0.kind { return true }
                return $0.kind == .tableHeaderRow
            }
        }
        var column: Int {
            for component in components { if case .tableCell(let column) = component.kind { return column } }
            return 0
        }
    }

    private static let linkDetector: NSDataDetector? = try? NSDataDetector(
        types: NSTextCheckingResult.CheckingType.link.rawValue
    )

    /// Plain web/mailto URLs safe to turn into clickable links (no credentials or exotic schemes).
    static func safeAutoLinkURL(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }
        switch scheme {
        case "http", "https":
            guard let host = url.host, !host.isEmpty, url.user == nil, url.password == nil else { return nil }
            return url
        case "mailto":
            guard !url.absoluteString.dropFirst("mailto:".count).isEmpty else { return nil }
            return url
        default:
            return nil
        }
    }

    /// Bare web/mailto links in plain text, in order (for user prompts, queued messages, and prose runs).
    static func detectedWebLinks(in text: String) -> [(range: NSRange, url: URL)] {
        guard text.contains("://") || text.localizedCaseInsensitiveContains("mailto:"),
              let detector = linkDetector else { return [] }
        let full = NSRange(location: 0, length: (text as NSString).length)
        return detector.matches(in: text, options: [], range: full).compactMap { match in
            guard let url = safeAutoLinkURL(match.url) else { return nil }
            return (match.range, url)
        }
    }

    /// Links permitted from Markdown runs: safe http(s) without embedded credentials, mailto/tel,
    /// and Cantrip's own internal link schemes (tabs, previews, app deep links).
    static func allowedMarkdownLink(_ url: URL?) -> URL? {
        guard let url, let scheme = url.scheme?.lowercased() else { return nil }
        if let safe = safeAutoLinkURL(url) { return safe }
        switch scheme {
        case "tel":
            let body = String(url.absoluteString.dropFirst("tel:".count))
            let allowed = CharacterSet(charactersIn: "0123456789+*#-,;() ")
            return !body.isEmpty && body.unicodeScalars.allSatisfy(allowed.contains)
                && body.contains(where: \.isNumber) ? url : nil
        case "cantrip-tab", "cantrip-preview", "cantripagent", "cantripfamiliar":
            return url
        default:
            return nil
        }
    }

    private static func blocks(_ markdown: String, style: Style) -> [Block]? {
        let color = style.secondary ? secondaryColor : labelColor
        let options = AttributedString.MarkdownParsingOptions(
            allowsExtendedAttributes: false, interpretedSyntax: .full,
            failurePolicy: .returnPartiallyParsedIfPossible)
        guard let parsed = try? AttributedString(markdown: markdown, options: options) else { return nil }
        var blocks: [Block] = []
        for run in parsed.runs {
            let components = run.presentationIntent?.components ?? []
            let identity = components.first?.identity ?? -1
            if blocks.last?.identity != identity { blocks.append(Block(identity: identity, components: components)) }
            let block = blocks[blocks.count - 1]
            var text = String(parsed[run.range].characters)
            let inline = run.inlinePresentationIntent ?? []
            let inTable = block.table != nil
            if inline.contains(.softBreak) {
                text = " "
            } else if inline.contains(.lineBreak)
                        || (inline.contains(.inlineHTML)
                            && text.range(of: #"^<br\s*/?>$"#, options: [.regularExpression, .caseInsensitive]) != nil) {
                text = inTable ? " " : "\u{2028}"
            }
            let chunk = NSMutableAttributedString(string: text, attributes: inlineAttributes(
                inline, link: allowedMarkdownLink(run.link), block: block, style: style, color: color))
            if run.link == nil, !block.isCode, !inline.contains(.code) {
                for detected in detectedWebLinks(in: text) {
                    chunk.addAttribute(.link, value: detected.url, range: detected.range)
                }
            }
            block.content.append(chunk)
        }
        return blocks
    }

    private static func render(_ markdown: String, style: Style) -> NSAttributedString {
        let base = PlatformFont.systemFont(ofSize: style.size)
        let color = style.secondary ? secondaryColor : labelColor
        guard let blocks = blocks(markdown, style: style) else {
            return NSAttributedString(string: markdown, attributes: [.font: base, .foregroundColor: color])
        }

        let out = NSMutableAttributedString()
        var previous: Block?
        // Each "\n" ends the paragraph before it, so it takes that paragraph's style.
        var ending: [NSAttributedString.Key: Any] = [.font: base]
        func newline() {
            if out.length > 0 { out.append(NSAttributedString(string: "\n", attributes: ending)) }
        }
        var index = 0
        while index < blocks.count {
            let block = blocks[index]
            if let table = block.table {
                var cells: [Block] = []
                while index < blocks.count, blocks[index].table?.identity == table.identity {
                    cells.append(blocks[index])
                    index += 1
                }
                let spacing = out.length == 0 ? 0 : style.size * 0.75
                newline()
                let rendered = renderTable(cells, kind: table.kind, style: style, color: color, spacingBefore: spacing)
                out.append(rendered)
                if rendered.length > 0 {
                    ending = [.font: base, .paragraphStyle: rendered.attribute(
                        .paragraphStyle, at: rendered.length - 1, effectiveRange: nil) as Any]
                }
                previous = cells.last
                continue
            }
            let paragraph = NSMutableParagraphStyle()
            paragraph.lineSpacing = style.size * 0.15
            paragraph.paragraphSpacingBefore = previous.map { spacing(before: block, after: $0, size: style.size) } ?? 0
            let line = NSMutableAttributedString()
            let list = listLayout(block, style: style)
            var indent = CGFloat(block.quoteDepth) * style.size + list.indent
            paragraph.firstLineHeadIndent = indent
            if let item = block.listItems.first, previous?.listItems.first?.identity != item.identity {
                // The item's first paragraph carries its marker, right-aligned before the text;
                // later paragraphs line up under the text.
                let marker = NSAttributedString(string: list.marker + "\t", attributes: [
                    .font: list.markerFont, .foregroundColor: color,
                ])
                paragraph.firstLineHeadIndent = indent - list.gap - ceil(marker.size().width)
                paragraph.tabStops = [NSTextTab(textAlignment: .left, location: indent)]
                line.append(marker)
            }
            if block.isCode {
                indent += style.size * 0.5
                paragraph.firstLineHeadIndent = indent
                paragraph.lineSpacing = style.size * 0.12
            }
            paragraph.headIndent = indent
            let content = NSMutableAttributedString(attributedString: block.content)
            while content.string.hasSuffix("\n") { content.deleteCharacters(in: NSRange(location: content.length - 1, length: 1)) }
            line.append(content)
            newline()
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
            out.append(line)
            ending = [.font: base, .paragraphStyle: paragraph]
            previous = block
            index += 1
        }
        return out
    }

    private static func spacing(before block: Block, after previous: Block, size: CGFloat) -> CGFloat {
        if block.headerLevel != nil { return size * 1.1 }
        if previous.headerLevel != nil { return size * 0.4 }
        if let list = block.outerList, list == previous.outerList {
            // Items of one list sit close; a second paragraph in an item gets a little more room.
            return block.listItems.first?.identity == previous.listItems.first?.identity ? size * 0.45 : size * 0.3
        }
        return size * 0.75
    }

    /// Where a list paragraph's text starts (each level as wide as its widest marker plus a gap)
    /// and its innermost item's marker.
    private static func listLayout(_ block: Block, style: Style)
        -> (indent: CGFloat, gap: CGFloat, marker: String, markerFont: PlatformFont) {
        let gap = min(style.size * 0.45, 10)
        let font = PlatformFont.monospacedDigitSystemFont(ofSize: style.size, weight: .regular)
        var levels: [(ordered: Bool, ordinal: Int)] = []
        for (index, component) in block.components.enumerated() {
            guard case .listItem(let ordinal) = component.kind else { continue }
            let ordered = index + 1 < block.components.count && block.components[index + 1].kind == .orderedList
            levels.insert((ordered, ordinal), at: 0)
        }
        guard let innermost = levels.last else { return (0, gap, "", font) }
        var indent = min(style.size * 0.5, 12)
        for (depth, level) in levels.enumerated() {
            let widest = level.ordered ? "88." : bullet(depth)
            indent += ceil(NSAttributedString(string: widest, attributes: [.font: font]).size().width) + gap
        }
        let marker = innermost.ordered ? "\(innermost.ordinal)." : bullet(levels.count - 1)
        return (indent, gap, marker, font)
    }

    private static func bullet(_ depth: Int) -> String { ["•", "◦", "▪"][depth % 3] }

    private static func inlineAttributes(_ inline: InlinePresentationIntent, link: URL?, block: Block,
                                         style: Style, color: PlatformColor) -> [NSAttributedString.Key: Any] {
        var size = style.size
        var bold = inline.contains(.stronglyEmphasized)
        var weight: PlatformFont.Weight = bold ? .semibold : .regular
        if let level = block.headerLevel {
            size *= [1.5, 1.3, 1.15, 1.05, 1, 1][min(max(level, 1), 6) - 1]
            weight = .semibold
            bold = true
        }
        if block.table != nil, block.row?.kind == .tableHeaderRow {
            weight = .semibold
            bold = true
        }
        var font: PlatformFont
        var attributes: [NSAttributedString.Key: Any] = [:]
        if block.isCode || inline.contains(.code) {
            font = PlatformFont.monospacedSystemFont(ofSize: size * (block.isCode ? 0.85 : 0.92), weight: bold ? .semibold : .regular)
            attributes[.backgroundColor] = codeBackground
        } else {
            font = PlatformFont.systemFont(ofSize: size, weight: weight)
            if inline.contains(.emphasized) { font = italic(font) }
        }
        attributes[.font] = font
        attributes[.foregroundColor] = block.isRule ? tertiaryColor : block.quoteDepth > 0 ? secondaryColor : color
        if inline.contains(.strikethrough) { attributes[.strikethroughStyle] = NSUnderlineStyle.single.rawValue }
        if let link { attributes[.link] = link }
        return attributes
    }

    /// Rows of tab-separated cells, with tab stops from the widest cell in each column, so a
    /// copied table pastes as columns.
    private static func renderTable(_ cells: [Block], kind: PresentationIntent.Kind, style: Style,
                                    color: PlatformColor, spacingBefore: CGFloat) -> NSAttributedString {
        var rows: [[Block]] = []
        var rowID: Int?
        for cell in cells {
            if cell.row?.identity != rowID || rows.isEmpty { rows.append([]); rowID = cell.row?.identity }
            rows[rows.count - 1].append(cell)
        }
        let columns = (rows.map { $0.map(\.column).max() ?? 0 }.max() ?? 0) + 1
        var widths = Array(repeating: CGFloat(0), count: columns)
        for row in rows {
            for cell in row { widths[cell.column] = max(widths[cell.column], ceil(cell.content.size().width)) }
        }
        var alignments: [PresentationIntent.TableColumn.Alignment] = []
        if case .table(let described) = kind { alignments = described.map(\.alignment) }
        let gap = style.size * 1.2
        var stops: [NSTextTab] = []
        var x: CGFloat = 0
        for column in 0..<columns {
            if column > 0 {
                let alignment = column < alignments.count ? alignments[column] : .left
                switch alignment {
                case .right: stops.append(NSTextTab(textAlignment: .right, location: x + widths[column]))
                case .center: stops.append(NSTextTab(textAlignment: .center, location: x + widths[column] / 2))
                default: stops.append(NSTextTab(textAlignment: .left, location: x))
                }
            }
            x += widths[column] + gap
        }
        let out = NSMutableAttributedString()
        for (number, row) in rows.enumerated() {
            let paragraph = NSMutableParagraphStyle()
            paragraph.tabStops = stops
            paragraph.lineSpacing = style.size * 0.1
            paragraph.paragraphSpacingBefore = number == 0 ? spacingBefore : style.size * 0.3
            let line = NSMutableAttributedString()
            var column = 0
            for cell in row.sorted(by: { $0.column < $1.column }) {
                while column < cell.column {
                    line.append(NSAttributedString(string: "\t", attributes: [.font: PlatformFont.systemFont(ofSize: style.size)]))
                    column += 1
                }
                line.append(cell.content)
            }
            line.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: line.length))
            if number > 0 { out.append(NSAttributedString(string: "\n", attributes: [.paragraphStyle: paragraph])) }
            out.append(line)
        }
        return out
    }

    // MARK: - Tables

    /// A top-level table (`Segment.table`) as cells for `CantripMarkdownTable`.
    final class Table {
        /// Every row, the header included, has one cell per column.
        let header: [NSAttributedString]
        let rows: [[NSAttributedString]]
        let metrics: TableMetrics

        init(header: [NSAttributedString], rows: [[NSAttributedString]], metrics: TableMetrics) {
            self.header = header
            self.rows = rows
            self.metrics = metrics
        }

        /// The header and rows as tab-separated lines, so a copied table pastes as columns.
        var tabSeparated: String {
            ([header] + rows).map { row in
                row.map { CantripRichText.plain($0.string).replacingOccurrences(of: "\t", with: " ") }.joined(separator: "\t")
            }.joined(separator: "\n")
        }

        /// A body row for VoiceOver: each cell after its column's heading, in order.
        func spoken(_ row: Int) -> String {
            rows[row].enumerated().compactMap { column, cell in
                let text = CantripRichText.plain(cell.string).trimmingCharacters(in: .whitespaces)
                guard !text.isEmpty else { return nil }
                let title = CantripRichText.plain(header[column].string).trimmingCharacters(in: .whitespaces)
                return title.isEmpty ? text : "\(title): \(text)"
            }.joined(separator: ", ")
        }
    }

    /// Joins a slash to the character after it inside a word ("tok/s", "41/50"), so a narrow
    /// column wraps between words instead of after the slash.
    static let wordJoiner = "\u{2060}"

    /// `text` without the word joiners table cells add.
    static func plain(_ text: String) -> String { text.replacingOccurrences(of: wordJoiner, with: "") }

    /// A table's columns: each one's widest cell on one line (`natural`) and its longest word
    /// (`minimum`), so cells wrap between words rather than inside them.
    struct TableMetrics: Hashable {
        var natural: [CGFloat]
        var minimum: [CGFloat]
        var gap: CGFloat
        /// The widest a column gets in a table that scrolls sideways.
        var widest: CGFloat

        /// The columns side by side, with the gaps between them.
        func width(_ widths: [CGFloat]) -> CGFloat {
            widths.reduce(0, +) + gap * CGFloat(max(0, widths.count - 1))
        }

        /// Columns that fit in `available`: one line each when they can, else each column narrowed
        /// in proportion to how much of it wraps, down to its longest word. Nil when even that
        /// is too wide.
        func fitting(_ available: CGFloat) -> [CGFloat]? {
            let room = available - gap * CGFloat(max(0, natural.count - 1))
            let most = natural.reduce(0, +)
            let least = minimum.reduce(0, +)
            if most <= room { return natural }
            guard least <= room, most > least else { return nil }
            let share = (room - least) / (most - least)
            return zip(natural, minimum).map { $1 + ($0 - $1) * share }
        }

        /// Columns for a table that scrolls sideways: one line up to `widest`, wrapping beyond it.
        var scrolling: [CGFloat] { zip(natural, minimum).map { max($1, min($0, widest)) } }
    }

    private static let word = try! NSRegularExpression(pattern: #"\S+"#)

    static func cachedTable(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String? = nil
    ) -> Table? {
        let key = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
        if let hit = tableLRU.get(key), hit.source == markdown { return hit.value }
        if messageID != nil {
            let sharedKey = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: nil)
            if let hit = tableLRU.get(sharedKey), hit.source == markdown { return hit.value }
        }
        return nil
    }

    static func prepareTable(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String? = nil
    ) async -> Table? {
        if let hit = cachedTable(markdown, style: style, isDark: isDark, messageID: messageID) {
            return hit
        }
        let key = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
        let task: Task<SendableTable, Never> = inFlightLock.withLock {
            if let existing = inFlightTables[key] { return existing }
            let created = Task.detached(priority: .userInitiated) {
                let parsed = table(markdown, style: style, isDark: isDark, messageID: messageID)
                inFlightLock.withLock {
                    inFlightTables.removeValue(forKey: key)
                }
                return SendableTable(value: parsed)
            }
            inFlightTables[key] = created
            return created
        }
        return await task.value.value
    }

    /// One `Segment.table` as cells, or nil when it doesn't parse as a table.
    static func table(
        _ markdown: String,
        style: Style,
        isDark: Bool = false,
        messageID: String? = nil
    ) -> Table? {
        let key = CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
        if let hit = tableLRU.get(key), hit.source == markdown { return hit.value }
        guard let cells = blocks(markdown, style: style)?.filter({ $0.table != nil }),
              let kind = cells.first?.table?.kind, cells.first?.row?.kind == .tableHeaderRow else { return nil }
        var rows: [[Block]] = []
        var rowID: Int?
        for cell in cells {
            if cell.row?.identity != rowID || rows.isEmpty { rows.append([]); rowID = cell.row?.identity }
            rows[rows.count - 1].append(cell)
        }
        var alignments: [PresentationIntent.TableColumn.Alignment] = []
        if case .table(let described) = kind { alignments = described.map(\.alignment) }
        let columns = max(alignments.count, (cells.map(\.column).max() ?? 0) + 1)
        let grid: [[NSAttributedString]] = rows.map { row in
            (0..<columns).map { column in
                let content = NSMutableAttributedString(
                    attributedString: row.first { $0.column == column }?.content ?? NSAttributedString())
                let paragraph = NSMutableParagraphStyle()
                paragraph.lineSpacing = style.size * 0.1
                switch column < alignments.count ? alignments[column] : .left {
                case .right: paragraph.alignment = .right
                case .center: paragraph.alignment = .center
                default: paragraph.alignment = .natural
                }
                content.addAttribute(.paragraphStyle, value: paragraph, range: NSRange(location: 0, length: content.length))
                let string = content.string as NSString
                for index in stride(from: string.length - 2, through: 1, by: -1) where string.character(at: index) == 0x2F {
                    let around = [string.character(at: index - 1), string.character(at: index + 1)]
                    guard !around.contains(where: { UnicodeScalar($0).map(CharacterSet.whitespaces.contains) ?? true }) else { continue }
                    content.insert(NSAttributedString(string: wordJoiner, attributes: content.attributes(at: index, effectiveRange: nil)),
                                   at: index + 1)
                }
                return content
            }
        }
        // Text measures a little differently in each text system: a point of slack keeps a
        // column that fits on one line from wrapping its last word.
        var natural = Array(repeating: CGFloat(0), count: columns)
        var minimum = natural
        let longestWord = style.size * 8
        for row in grid {
            for (column, cell) in row.enumerated() {
                natural[column] = max(natural[column], ceil(cell.size().width) + 1)
                let string = cell.string as NSString
                for match in word.matches(in: cell.string, range: NSRange(location: 0, length: string.length)) {
                    let width = ceil(cell.attributedSubstring(from: match.range).size().width) + 1
                    minimum[column] = max(minimum[column], min(width, longestWord))
                }
            }
        }
        natural = zip(natural, minimum).map { max($0, $1) }
        let table = Table(header: grid[0], rows: Array(grid.dropFirst()), metrics: TableMetrics(
            natural: natural, minimum: minimum, gap: style.size * 0.75, widest: style.size * 14))
        tableLRU.set(CachedEntry(source: markdown, value: table), forKey: key, cost: max(256, markdown.utf8.count * 4))
        return table
    }

    static func copy(_ text: String) {
        #if canImport(UIKit)
        UIPasteboard.general.string = text
        #else
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        #endif
    }

    // MARK: - Platform

    #if canImport(UIKit)
    static var labelColor: PlatformColor { .label }
    static var secondaryColor: PlatformColor { .secondaryLabel }
    static var tertiaryColor: PlatformColor { .tertiaryLabel }
    static var codeBackground: PlatformColor { .tertiarySystemFill }

    private static func italic(_ font: PlatformFont) -> PlatformFont {
        guard let descriptor = font.fontDescriptor.withSymbolicTraits(
            font.fontDescriptor.symbolicTraits.union(.traitItalic)) else { return font }
        return UIFont(descriptor: descriptor, size: font.pointSize)
    }
    #else
    static var labelColor: PlatformColor { .labelColor }
    static var secondaryColor: PlatformColor { .secondaryLabelColor }
    static var tertiaryColor: PlatformColor { .tertiaryLabelColor }
    static var codeBackground: PlatformColor { .quaternaryLabelColor }

    private static func italic(_ font: PlatformFont) -> PlatformFont {
        let descriptor = font.fontDescriptor.withSymbolicTraits(font.fontDescriptor.symbolicTraits.union(.italic))
        return NSFont(descriptor: descriptor, size: font.pointSize) ?? font
    }
    #endif
}

// MARK: - Sizing

extension CantripRichText {
    /// A text view's size for a SwiftUI proposal, like `Text`: a zero width (the minimum) takes
    /// no room, no width or an unlimited one (the ideal) is the unwrapped text, and a width wraps
    /// the text to it. `measure` lays the text out at a width (nil = unwrapped); sizes are cached
    /// by width until the text changes.
    static func fit(_ proposal: ProposedViewSize, cache: inout [CGFloat: CGSize],
                    measure: (CGFloat?) -> CGSize) -> CGSize {
        guard let proposed = proposal.width else { return cached(-1, &cache) { measure(nil) } }
        if proposed <= 0 { return .zero }
        if !proposed.isFinite { return cached(-1, &cache) { measure(nil) } }
        let roundedKey = (proposed * 2).rounded() / 2
        let measured = cached(roundedKey, &cache) { CGSize(width: roundedKey, height: measure(roundedKey).height) }
        return CGSize(width: proposed, height: measured.height)
    }

    private static func cached(_ key: CGFloat, _ cache: inout [CGFloat: CGSize], _ make: () -> CGSize) -> CGSize {
        if let size = cache[key] { return size }
        if cache.count >= 48 { cache.removeAll(keepingCapacity: true) }
        let size = make()
        cache[key] = size
        return size
    }

    /// `text` laid out at `width` (nil = unwrapped) by a private TextKit stack, with the same
    /// zero line padding as the views.
    static func measure(_ text: NSAttributedString, width: CGFloat?) -> CGSize {
        let storage = NSTextStorage(attributedString: text)
        let layout = NSLayoutManager()
        let container = NSTextContainer(size: CGSize(width: width ?? 100_000, height: .greatestFiniteMagnitude))
        container.lineFragmentPadding = 0
        layout.addTextContainer(container)
        storage.addLayoutManager(layout)
        layout.ensureLayout(for: container)
        let used = layout.usedRect(for: container)
        return CGSize(width: ceil(used.width), height: ceil(used.height))
    }
}

// MARK: - Views

/// A cursor over the *rendered* string. Keep at most a short suffix of grapheme ends, in
/// TextKit coordinates. No Markdown, transcript mutations or timers on the display clock.
struct CantripStreamPace {
    private(set) var visible = 0
    private var ends: [(offset: Int, space: Bool)] = []
    private var lastArrival: TimeInterval?
    private var lastFrame: TimeInterval = 0
    private var deadline: TimeInterval = 0
    private var window: TimeInterval = 0.09

    var pending: Bool { !ends.isEmpty }

    mutating func receive(from previous: String, to text: String, at now: TimeInterval) {
        let length = text.utf16.count
        defer { lastArrival = now }
        guard !previous.isEmpty, length <= 16_384, length > previous.utf16.count,
              text.hasPrefix(previous), text.utf8.starts(with: previous.utf8) else {
            // First paint, a revised Markdown span, or a very large unbroken code block.
            ends.removeAll()
            visible = length
            return
        }
        if let lastArrival {
            window = min(0.13, max(0.055, 0.6 * window + 0.4 * min(now - lastArrival, 0.18)))
        }
        if !pending || now >= deadline {
            visible = previous.utf16.count
            lastFrame = now
            deadline = now + window
        }
        // A burst can move the lower bound forward but never extend an outstanding deadline.
        ends.removeAll(keepingCapacity: true)
        var index = text.endIndex
        var offset = length
        while offset > visible && ends.count < 96 {
            text.formIndex(before: &index)
            let character = text[index]
            ends.append((offset, character.isWhitespace))
            offset -= character.utf16.count
        }
        visible = offset
        if ends.count == 1 { advance(at: deadline) }
    }

    mutating func advance(at now: TimeInterval) {
        guard pending, now > lastFrame else { return }
        let fraction = now >= deadline ? 1 : (now - lastFrame) / (deadline - lastFrame)
        var count = max(1, Int(ceil(Double(ends.count) * fraction)))
        // Prefer the next word boundary if it is close; long words and CJK still progress.
        for step in count...min(count + 2, ends.count) where ends[ends.count - step].space {
            count = step
            break
        }
        visible = ends[ends.count - count].offset
        ends.removeLast(count)
        lastFrame = now
    }
}

/// Only the live segment mounts a display clock, and only while there is text to reveal.
struct CantripStreamReveal<Content: View>: View {
    let text: String
    @ViewBuilder let content: (Int) -> Content
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.accessibilityVoiceOverEnabled) private var voiceOver
    @State private var pace = CantripStreamPace()
    @State private var received = ""

    var body: some View {
        let enabled = !reduceMotion && !voiceOver && text.utf16.count <= 16_384
        // Keep the old prefix until onChange accepts the new target, never flash the entire
        // burst first. A replacement (including a combining mark extending the tail) wins now.
        let canPace = enabled && !received.isEmpty && (pace.pending || text != received)
            && text.hasPrefix(received) && Range(NSRange(location: 0, length: pace.visible), in: text) != nil
        content(canPace ? pace.visible : text.utf16.count)
            .onChange(of: enabled ? text : "", initial: true) { _, next in
                pace.receive(from: received, to: next, at: ProcessInfo.processInfo.systemUptime)
                received = next
            }
            .background {
                if canPace && pace.pending {
                    TimelineView(.animation(minimumInterval: 1.0 / 30)) { frame in
                        Color.clear.onChange(of: frame.date) {
                            pace.advance(at: ProcessInfo.processInfo.systemUptime)
                        }
                    }
                }
            }
    }
}

private struct CantripReplyText: View {
    let text: NSAttributedString
    let streaming: Bool
    var onOpenURL: (URL) -> Void = { _ in }

    var body: some View {
        if streaming {
            CantripStreamReveal(text: text.string) { length in
                let prefix = length == text.length ? text
                    : text.attributedSubstring(from: NSRange(location: 0, length: length))
                CantripSelectableText(text: prefix, onOpenURL: onOpenURL)
            }
        } else {
            CantripSelectableText(text: text, onOpenURL: onOpenURL)
        }
    }
}

/// Prose markdown (no code fences or image lines; see `CantripRichText.segments`) as one
/// selectable text view at the body or small text size. Uses the bounded off-main-thread Markdown
/// LRU cache so scrolling long transcripts never hitches SwiftUI `body` evaluation.
struct CantripMarkdownText: View {
    let markdown: String
    var size: CantripRichText.Size = .body
    var secondary = false
    var messageID: String? = nil
    var streaming = false
    var onOpenURL: (URL) -> Void = { _ in }
    #if canImport(UIKit)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    #endif
    @Environment(\.colorScheme) private var colorScheme
    @State private var asyncRendered: (
        key: CantripRichText.CacheKey,
        source: String,
        style: CantripRichText.Style,
        isDark: Bool,
        messageID: String?,
        value: NSAttributedString
    )?

    private var isDark: Bool { colorScheme == .dark }

    private var cacheKey: CantripRichText.CacheKey {
        CantripRichText.CacheKey(markdown: markdown, style: style, isDark: isDark, messageID: messageID)
    }

    private var displayedText: NSAttributedString {
        if let hit = CantripRichText.cachedAttributed(markdown, style: style, isDark: isDark, messageID: messageID) {
            return hit
        }
        if let asyncRendered, asyncRendered.key == cacheKey {
            return asyncRendered.value
        }
        // Stale-while-revalidate during live streaming: keep the already-parsed rich prefix and
        // append only the unparsed tail so message height never shrinks back to plainFallback.
        if let prev = asyncRendered,
           prev.style == style,
           prev.isDark == isDark,
           prev.messageID == messageID,
           !prev.source.isEmpty,
           markdown.count >= prev.source.count,
           markdown.hasPrefix(prev.source) {
            let tail = String(markdown.dropFirst(prev.source.count))
            return CantripRichText.appendingPlainTail(tail, to: prev.value, style: style)
        }
        if let prefix = CantripRichText.cachedPrefixAttributed(
            markdown, style: style, isDark: isDark, messageID: messageID
        ) {
            let tail = String(markdown.dropFirst(prefix.source.count))
            return CantripRichText.appendingPlainTail(tail, to: prefix.value, style: style)
        }
        if markdown.utf8.count < 160 {
            return CantripRichText.attributed(markdown, style: style, isDark: isDark, messageID: messageID)
        }
        return CantripRichText.plainFallback(markdown, style: style)
    }

    var body: some View {
        let key = cacheKey
        CantripReplyText(text: displayedText, streaming: streaming, onOpenURL: onOpenURL)
            .task(id: key) {
                if let hit = CantripRichText.cachedAttributed(
                    markdown, style: style, isDark: isDark, messageID: messageID
                ) {
                    if asyncRendered?.key != key {
                        asyncRendered = (key: key, source: markdown, style: style, isDark: isDark, messageID: messageID, value: hit)
                    }
                    return
                }
                // During rapid live SSE streaming, coalesce mid-stream Markdown reparses lightly
                // (160ms / 180 bytes) so bullets and headings format incrementally without a sudden
                // multi-paragraph shrink bounce or redundant 20ms-later double layouts.
                let prefixLen: Int? = {
                    if let prev = asyncRendered,
                       prev.style == style,
                       prev.isDark == isDark,
                       prev.messageID == messageID,
                       !prev.source.isEmpty,
                       markdown.hasPrefix(prev.source) {
                        return prev.source.count
                    }
                    return CantripRichText.cachedPrefixAttributed(
                        markdown, style: style, isDark: isDark, messageID: messageID
                    )?.source.count
                }()
                if let prefixLen, (markdown.count - prefixLen) < 180 {
                    // check:allow-timer: bounded 160ms debounce for smooth incremental Markdown reparse
                    try? await Task.sleep(nanoseconds: 160_000_000)
                    guard !Task.isCancelled else { return }
                }
                let parsed = await CantripRichText.prepareAttributed(
                    markdown, style: style, isDark: isDark, messageID: messageID
                )
                guard !Task.isCancelled else { return }
                asyncRendered = (key: key, source: markdown, style: style, isDark: isDark, messageID: messageID, value: parsed)
            }
    }

    var style: CantripRichText.Style {
        CantripRichText.Style(size: Self.pointSize(size, dynamicTypeSize: dynamicTypeSizeValue), secondary: secondary)
    }

    #if canImport(UIKit)
    private var dynamicTypeSizeValue: DynamicTypeSize { dynamicTypeSize }

    static func pointSize(_ size: CantripRichText.Size, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return UIFont.preferredFont(forTextStyle: size == .body ? .body : .subheadline, compatibleWith: traits).pointSize
    }
    #else
    private var dynamicTypeSizeValue: DynamicTypeSize { .large }

    static func pointSize(_ size: CantripRichText.Size, dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        NSFont.preferredFont(forTextStyle: size == .body ? .body : .callout).pointSize
    }
    #endif
}

/// A code fence in a rounded box; its text selects like the prose around it.
struct CantripCodeBlockText: View {
    let code: String
    var size: CantripRichText.Size = .body
    var secondary = false
    var streaming = false
    #if canImport(UIKit)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    private var points: CGFloat { CantripMarkdownText.pointSize(size, dynamicTypeSize: dynamicTypeSize) }
    #else
    private var points: CGFloat { CantripMarkdownText.pointSize(size, dynamicTypeSize: .large) }
    #endif

    @State private var memo = CantripCodeMemo()

    var body: some View {
        CantripReplyText(text: memo.attributed(
            code, style: CantripRichText.Style(size: points, secondary: secondary)), streaming: streaming)
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color.primary.opacity(0.06), in: RoundedRectangle(cornerRadius: 8))
    }
}

/// A top-level markdown table (`CantripRichText.Segment.table`) as a grid. Columns are as wide as
/// their cells on one line, narrowed to fit by wrapping between words; a table too wide even then
/// scrolls sideways. Each cell selects like the prose and its menu adds Copy Table (tab-separated
/// columns); VoiceOver reads each row as its cells in order, each after its column's heading.
struct CantripMarkdownTable: View {
    let markdown: String
    var size: CantripRichText.Size = .body
    var secondary = false
    var messageID: String? = nil
    var onOpenURL: (URL) -> Void = { _ in }
    #if canImport(UIKit)
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    /// A step below the prose (subheadline, or footnote in notes), so a phone fits more columns.
    private var points: CGFloat {
        let traits = UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))
        return UIFont.preferredFont(forTextStyle: size == .body ? .subheadline : .footnote, compatibleWith: traits).pointSize
    }
    #else
    private var points: CGFloat { CantripMarkdownText.pointSize(size, dynamicTypeSize: .large) }
    #endif
    @Environment(\.displayScale) private var displayScale
    @Environment(\.colorScheme) private var colorScheme
    @State private var asyncTable: (
        key: CantripRichText.CacheKey,
        style: CantripRichText.Style,
        isDark: Bool,
        messageID: String?,
        value: CantripRichText.Table?
    )?

    static let inset: CGFloat = 10

    private var tableStyle: CantripRichText.Style {
        CantripRichText.Style(size: points, secondary: secondary)
    }

    private var isDark: Bool { colorScheme == .dark }

    private var cacheKey: CantripRichText.CacheKey {
        CantripRichText.CacheKey(markdown: markdown, style: tableStyle, isDark: isDark, messageID: messageID)
    }

    private var resolvedTable: CantripRichText.Table? {
        if let hit = CantripRichText.cachedTable(markdown, style: tableStyle, isDark: isDark, messageID: messageID) {
            return hit
        }
        if let asyncTable, asyncTable.key == cacheKey {
            return asyncTable.value
        }
        if let prev = asyncTable,
           prev.style == tableStyle,
           prev.isDark == isDark,
           prev.messageID == messageID,
           let value = prev.value {
            return value
        }
        if markdown.utf8.count < CantripRichText.asyncParseThresholdBytes {
            return CantripRichText.table(markdown, style: tableStyle, isDark: isDark, messageID: messageID)
        }
        return nil
    }

    var body: some View {
        let key = cacheKey
        Group {
            if let table = resolvedTable {
                ViewThatFits(in: .horizontal) {
                    grid(table, scrolls: false)
                    ScrollView(.horizontal) { grid(table, scrolls: true) }
                        .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("Table")
            } else {
                CantripMarkdownText(
                    markdown: markdown, size: size, secondary: secondary,
                    messageID: messageID, onOpenURL: onOpenURL
                )
            }
        }
        .task(id: key) {
            if let hit = CantripRichText.cachedTable(
                markdown, style: tableStyle, isDark: isDark, messageID: messageID
            ) {
                if asyncTable?.key != key {
                    asyncTable = (key: key, style: tableStyle, isDark: isDark, messageID: messageID, value: hit)
                }
                return
            }
            let parsed = await CantripRichText.prepareTable(
                markdown, style: tableStyle, isDark: isDark, messageID: messageID
            )
            guard !Task.isCancelled else { return }
            asyncTable = (key: key, style: tableStyle, isDark: isDark, messageID: messageID, value: parsed)
        }
    }

    private func grid(_ table: CantripRichText.Table, scrolls: Bool) -> some View {
        let copy = table.tabSeparated
        return VStack(alignment: .leading, spacing: 0) {
            row(table.header, table: table, scrolls: scrolls)
                .accessibilityHidden(true)
            ForEach(Array(table.rows.enumerated()), id: \.offset) { index, cells in
                row(cells, table: table, scrolls: scrolls)
                    .overlay(alignment: .top) {
                        Rectangle()
                            .fill(Color.primary.opacity(index == 0 ? 0.22 : 0.1))
                            .frame(height: 1 / displayScale)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(table.spoken(index))
                    .accessibilityAction(named: "Copy Table") { CantripRichText.copy(copy) }
            }
        }
        .padding(.horizontal, Self.inset)
        .background(Color.primary.opacity(0.05), in: RoundedRectangle(cornerRadius: 8))
    }

    private func row(_ cells: [NSAttributedString], table: CantripRichText.Table, scrolls: Bool) -> some View {
        CantripTableRowLayout(metrics: table.metrics, scrolls: scrolls) {
            ForEach(Array(cells.enumerated()), id: \.offset) { _, cell in
                CantripSelectableText(text: cell, onOpenURL: onOpenURL, copyTable: table.tabSeparated)
            }
        }
        .padding(.vertical, points * 0.4)
    }
}

/// A table row: its cells side by side at the table's column widths for the proposed width
/// (`TableMetrics`), as tall as its tallest cell. Every row of a table gets the same proposal,
/// so their columns line up.
struct CantripTableRowLayout: Layout {
    let metrics: CantripRichText.TableMetrics
    /// Columns for a sideways-scrolling table, whatever the proposal.
    let scrolls: Bool

    /// Without a width (the ideal size), the narrowest the columns go.
    func widths(_ proposed: CGFloat?) -> [CGFloat] {
        if scrolls { return metrics.scrolling }
        guard let proposed, proposed.isFinite else { return metrics.minimum }
        return metrics.fitting(proposed) ?? metrics.minimum
    }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let widths = widths(proposal.width)
        var height: CGFloat = 0
        for (subview, width) in zip(subviews, widths) {
            height = max(height, subview.sizeThatFits(ProposedViewSize(width: width, height: nil)).height)
        }
        return CGSize(width: metrics.width(widths), height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        for (subview, width) in zip(subviews, widths(proposal.width)) {
            subview.place(at: CGPoint(x: x, y: bounds.minY), anchor: .topLeading,
                          proposal: ProposedViewSize(width: width, height: nil))
            x += width + metrics.gap
        }
    }
}

#if canImport(UIKit)
/// Copies without the word joiners table cells add (`CantripRichText.wordJoiner`).
final class CantripTextView: UITextView {
    override func copy(_ sender: Any?) {
        super.copy(sender)
        if let copied = UIPasteboard.general.string, copied.contains(CantripRichText.wordJoiner) {
            UIPasteboard.general.string = CantripRichText.plain(copied)
        }
    }
}

/// Read-only attributed text with native range selection (handles, Copy, Look Up, Translate)
/// that sizes to its width like `Text`.
struct CantripSelectableText: UIViewRepresentable {
    let text: NSAttributedString
    var onOpenURL: (URL) -> Void = { _ in }
    /// A table cell's whole table as tab-separated text, offered as Copy Table in the edit menu.
    var copyTable: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeUIView(context: Context) -> UITextView {
        let view = CantripTextView(usingTextLayoutManager: true)
        view.isEditable = false
        view.isSelectable = true
        view.isScrollEnabled = false
        view.backgroundColor = .clear
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.dataDetectorTypes = []
        view.linkTextAttributes = [
            .foregroundColor: UIColor.link,
            .underlineStyle: NSUnderlineStyle.single.rawValue,
        ]
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateUIView(_ view: UITextView, context: Context) {
        context.coordinator.onOpenURL = onOpenURL
        context.coordinator.copyTable = copyTable
        // Same text (often the exact cached instance): leave the view alone, so layout doesn't restart.
        if context.coordinator.text !== text && context.coordinator.text?.isEqual(to: text) != true {
            let shown = context.coordinator.text
            context.coordinator.text = text
            context.coordinator.sizes = [:]
            // A reply being revealed only gains text at its end (`CantripRichTextAppend.swift`).
            if CantripRichText.appendTail(of: text, after: shown, to: view.textStorage) {
                view.invalidateIntrinsicContentSize()
            } else {
                view.attributedText = text
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UITextView, context: Context) -> CGSize? {
        CantripRichText.fit(proposal, cache: &context.coordinator.sizes) { width in
            let fitted = uiView.sizeThatFits(CGSize(width: width ?? 100_000, height: .greatestFiniteMagnitude))
            return CGSize(width: ceil(fitted.width), height: ceil(fitted.height))
        }
    }

    final class Coordinator: NSObject, UITextViewDelegate {
        var text: NSAttributedString?
        var sizes: [CGFloat: CGSize] = [:]
        var onOpenURL: (URL) -> Void = { _ in }
        var copyTable: String?

        func textView(_ textView: UITextView, primaryActionFor textItem: UITextItem,
                      defaultAction: UIAction) -> UIAction? {
            guard case .link(let url) = textItem.content else { return defaultAction }
            return UIAction { [weak self] _ in self?.onOpenURL(url) }
        }

        func textView(_ textView: UITextView, menuConfigurationFor textItem: UITextItem,
                      defaultMenu: UIMenu) -> UITextItem.MenuConfiguration? {
            // Web links get the system preview; app links (tabs, previews) only open on tap.
            if case .link(let url) = textItem.content, url.scheme != "https", url.scheme != "http" { return nil }
            return UITextItem.MenuConfiguration(menu: defaultMenu)
        }

        func textView(_ textView: UITextView, editMenuForTextIn range: NSRange,
                      suggestedActions: [UIMenuElement]) -> UIMenu? {
            guard let table = copyTable else { return nil }
            var actions = suggestedActions
            actions.insert(UIAction(title: "Copy Table", image: UIImage(systemName: "tablecells")) { _ in
                CantripRichText.copy(table)
            }, at: min(1, actions.count))
            return UIMenu(children: actions)
        }
    }
}
#else
/// Copies without the word joiners table cells add (`CantripRichText.wordJoiner`).
final class CantripTextView: NSTextView {
    override func copy(_ sender: Any?) {
        super.copy(sender)
        let pasteboard = NSPasteboard.general
        if let copied = pasteboard.string(forType: .string), copied.contains(CantripRichText.wordJoiner) {
            pasteboard.clearContents()
            pasteboard.setString(CantripRichText.plain(copied), forType: .string)
        }
    }
}

/// Read-only attributed text with native selection (drag, Copy, Look Up) that sizes to its width
/// like `Text`.
struct CantripSelectableText: NSViewRepresentable {
    let text: NSAttributedString
    var onOpenURL: (URL) -> Void = { url in NSWorkspace.shared.open(url) }
    /// A table cell's whole table as tab-separated text, offered as Copy Table in the context menu.
    var copyTable: String?

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSTextView {
        let view = CantripTextView(usingTextLayoutManager: false)
        view.isEditable = false
        view.isSelectable = true
        view.drawsBackground = false
        view.isRichText = true
        view.textContainerInset = .zero
        view.textContainer?.lineFragmentPadding = 0
        view.textContainer?.widthTracksTextView = true
        view.isVerticallyResizable = false
        view.isHorizontallyResizable = false
        view.isAutomaticLinkDetectionEnabled = false
        view.delegate = context.coordinator
        view.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        view.setContentHuggingPriority(.defaultLow, for: .horizontal)
        return view
    }

    func updateNSView(_ view: NSTextView, context: Context) {
        context.coordinator.onOpenURL = onOpenURL
        context.coordinator.copyTable = copyTable
        // Same text (often the exact cached instance): leave the view alone, so layout doesn't restart.
        if context.coordinator.text !== text && context.coordinator.text?.isEqual(to: text) != true {
            let shown = context.coordinator.text
            context.coordinator.text = text
            context.coordinator.sizes = [:]
            // A reply being revealed only gains text at its end (`CantripRichTextAppend.swift`).
            if !CantripRichText.appendTail(of: text, after: shown, to: view.textStorage) {
                view.textStorage?.setAttributedString(text)
            }
        }
    }

    func sizeThatFits(_ proposal: ProposedViewSize, nsView: NSTextView, context: Context) -> CGSize? {
        // Measured off-screen: resizing the view's own container here, inside AppKit's
        // constraints pass, can send a split view into a layout loop.
        CantripRichText.fit(proposal, cache: &context.coordinator.sizes) { width in
            CantripTextMeasurer.shared.measure(text, width: width)
        }
    }

    final class Coordinator: NSObject, NSTextViewDelegate {
        var text: NSAttributedString?
        var sizes: [CGFloat: CGSize] = [:]
        var onOpenURL: (URL) -> Void = { _ in }
        var copyTable: String?

        func textView(_ textView: NSTextView, clickedOnLink link: Any, at charIndex: Int) -> Bool {
            guard let url = link as? URL ?? (link as? String).flatMap(URL.init(string:)) else { return false }
            onOpenURL(url)
            return true
        }

        func textView(_ view: NSTextView, menu: NSMenu, for event: NSEvent, at charIndex: Int) -> NSMenu? {
            guard copyTable != nil else { return menu }
            let item = NSMenuItem(title: "Copy Table", action: #selector(copyTableText), keyEquivalent: "")
            item.target = self
            let copy = menu.items.firstIndex { $0.action == #selector(NSText.copy(_:)) }
            menu.insertItem(item, at: copy.map { $0 + 1 } ?? 0)
            return menu
        }

        @objc func copyTableText() {
            if let copyTable { CantripRichText.copy(copyTable) }
        }
    }
}
#endif
