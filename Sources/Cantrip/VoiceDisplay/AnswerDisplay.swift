import Foundation

/// A finished answer as a display made of general blocks, for the screen beside a voice call.
///
/// It reads the answer's own Markdown: headings and bold lines name groups, bullets become rows with
/// their link, tables stay tables, "label: value" bullets become facts and everything else is text.
/// Nothing is looked up or added here, so whatever the display says, the answer said, and an answer
/// of a kind nobody planned for still gets a fitting one.
enum AnswerDisplay {
    static let kind = "answer"
    /// Shorter than this, with no structure of its own, an answer is only worth hearing.
    static let minimumProse = 280
    static let maximumBlocks = 40
    static let maximumItems = 30

    static func compose(_ reply: String, id: String, cards: [CardDocument] = []) -> VoiceDisplay? {
        var reader = Reader()
        let visible = CantripRichText.strippingHiddenProtocolFences(reply)
        for line in visible.components(separatedBy: .newlines) { reader.read(line) }
        reader.finish()
        var blocks = reader.blocks
        let isStructured = blocks.contains { ["heading", "list", "facts", "table"].contains($0.type) }
        guard !blocks.isEmpty || !cards.isEmpty,
              isStructured || !cards.isEmpty || visible.count >= minimumProse else { return nil }

        var title = reader.title
        if title == nil, let first = blocks.first, first.type == "text", let text = first.text, let split = leadTitle(text) {
            title = split.title
            if let rest = split.rest { blocks[0].text = rest } else { blocks.removeFirst() }
        }
        if blocks.count > maximumBlocks {
            blocks = Array(blocks.prefix(maximumBlocks)) + [VoiceDisplayBlock("text", text: "The rest is in the chat.")]
        }
        var display = VoiceDisplay(id: id, kind: kind, title: title ?? "Here's the answer", complete: true, blocks: blocks)
        display.cards = cards
        return display
    }

    /// "Here are the best picks for Toronto this weekend. Times come from…" names itself.
    static func leadTitle(_ text: String) -> (title: String, rest: String?)? {
        let end = text.range(of: #"[.!?:](?=\s|$)"#, options: .regularExpression) ?? text.endIndex..<text.endIndex
        let isShortened = text.range(of: #"^here(?:'|’)?(?:s| is| are) "#, options: [.regularExpression, .caseInsensitive])
        var title = String(text[(isShortened?.upperBound ?? text.startIndex)..<end.lowerBound])
        if isShortened != nil {
            title = title.replacingOccurrences(of: #"^(?:the|a|an|some|your) "#, with: "", options: [.regularExpression, .caseInsensitive])
        }
        guard (3...70).contains(title.count) else { return nil }
        let rest = text[end.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        return (capitalized(title), rest.isEmpty ? nil : rest)
    }

    // MARK: Inline Markdown

    struct Link: Equatable { var label: String; var url: String }

    private static let linkPattern = #"\[([^\[\]]+)\]\((https?://(?:[^\s()]|\([^\s()]*\))+)(?:\s+"[^"]*")?\)"#

    /// The text without its Markdown marks, and the public links it had.
    static func inline(_ raw: String) -> (text: String, links: [Link]) {
        var text = raw
        var links: [Link] = []
        if let regex = try? NSRegularExpression(pattern: linkPattern) {
            for match in regex.matches(in: raw, range: NSRange(raw.startIndex..., in: raw)).reversed() {
                guard let whole = Range(match.range, in: text), let label = Range(match.range(at: 1), in: raw),
                      let url = Range(match.range(at: 2), in: raw) else { continue }
                if let safe = safeLink(String(raw[url])) { links.insert(Link(label: marks(String(raw[label])), url: safe), at: 0) }
                text.replaceSubrange(whole, with: raw[label])
            }
        }
        return (marks(text), links)
    }

    /// Only a public web page: never the home network, a signed link or another scheme.
    static func safeLink(_ raw: String) -> String? {
        raw.count <= 2_000 && LinkPreviewSecurity.isAllowed(urlString: raw) ? raw : nil
    }

    private static func marks(_ raw: String) -> String {
        raw.replacingOccurrences(of: #"\*\*|__|`"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"(?<![\w*])\*(?=\S)([^*\n]+?)(?<=\S)\*(?![\w*])"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"(?<!\w)_(?=\S)([^_\n]+?)(?<=\S)_(?!\w)"#, with: "$1", options: .regularExpression)
            .replacingOccurrences(of: #"\\([*_`\[\]#|])"#, with: "$1", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    static func capitalized(_ text: String) -> String {
        // "iPhone" keeps its own first letter.
        guard let first = text.first, first.isLowercase, text.dropFirst().first?.isUppercase != true else { return text }
        return first.uppercased() + text.dropFirst()
    }

    // MARK: Lines

    /// One bullet: its bold or linked opening words name the row, the rest describes it.
    struct Row: Equatable {
        var title: String
        var detail: String?
        var links: [Link]
        /// It opened with bold words or a link, so it names something.
        var isNamed: Bool

        init(_ raw: String) {
            let whole = AnswerDisplay.inline(raw)
            links = whole.links
            let lead = raw.range(of: #"^\*\*(?:[^*]|\*(?!\*))+\*\*"#, options: .regularExpression)
                ?? raw.range(of: "^" + AnswerDisplay.linkPattern, options: .regularExpression)
                ?? raw.range(of: #"^[^:.\s][^:.]{0,38}(?=: )"#, options: .regularExpression)
            guard let lead else {
                (title, detail, isNamed) = (whole.text, nil, false)
                return
            }
            isNamed = true
            title = AnswerDisplay.inline(String(raw[lead])).text.trimmingCharacters(in: CharacterSet(charactersIn: ": "))
            // What joins the name to its words goes, but a dash right before a figure is its minus sign.
            let rest = AnswerDisplay.inline(String(raw[lead.upperBound...])).text
                .replacingOccurrences(of: #"^(?:[\s:,—]|[-–](?![\d.$€£]))+"#, with: "", options: .regularExpression)
            detail = rest.isEmpty ? nil : AnswerDisplay.capitalized(rest)
        }
    }

    private struct Reader {
        var title: String?
        var blocks: [VoiceDisplayBlock] = []
        private var heading: String?
        private var prose: [String] = []
        private var rows: [Row] = []
        private var table: [[String]] = []
        /// Inside a code fence: its lines are shown as they are.
        private var code: [String]?

        mutating func read(_ raw: String) {
            let line = raw.trimmingCharacters(in: .whitespaces)
            if line.hasPrefix("```") || line.hasPrefix("~~~") {
                if let lines = code {
                    if !lines.isEmpty { add(VoiceDisplayBlock("text", text: String(lines.joined(separator: "\n").prefix(2_000)))) }
                    code = nil
                } else {
                    flush()
                    code = []
                }
                return
            }
            if code != nil { code?.append(raw); return }
            if line.hasPrefix("|") {
                flushProse(); flushRows()
                let cells = CantripRichText.tableCells(line).map { AnswerDisplay.inline($0).text }
                if !cells.allSatisfy({ !$0.isEmpty && $0.allSatisfy { ":- ".contains($0) } }) { table.append(cells) }
                return
            }
            flushTable()
            guard !line.isEmpty else { flushProse(); return }
            if line.range(of: #"^(?:-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil { return flush() }
            if let mark = line.range(of: #"^#{1,6}\s+"#, options: .regularExpression) {
                let text = AnswerDisplay.inline(String(line[mark.upperBound...])).text
                if title == nil, blocks.isEmpty, prose.isEmpty, rows.isEmpty, heading == nil { title = text } else { name(text) }
                return
            }
            if line.range(of: #"^\*\*(?:[^*]|\*(?!\*))+\*\*:?$"#, options: .regularExpression) != nil {
                return name(AnswerDisplay.inline(line).text.trimmingCharacters(in: CharacterSet(charactersIn: ": ")))
            }
            let bullet = line.range(of: #"^[-*+•]\s+(?:\[[ xX]\]\s+)?"#, options: .regularExpression)
            let number = line.range(of: #"^\d{1,3}[.)]\s+"#, options: .regularExpression)
            if let mark = bullet ?? number {
                // A short line that ends in a colon introduces its list.
                if rows.isEmpty, let last = prose.last, prose.count == 1, last.hasSuffix(":"), last.count <= 70 {
                    prose = []
                    name(AnswerDisplay.inline(last).text.trimmingCharacters(in: CharacterSet(charactersIn: ": ")))
                }
                flushProse()
                let body = String(line[mark.upperBound...])
                if raw.first?.isWhitespace == true, !rows.isEmpty {
                    let more = AnswerDisplay.inline(body)
                    rows[rows.count - 1].detail = [rows[rows.count - 1].detail, "• " + more.text].compactMap { $0 }.joined(separator: "\n")
                    rows[rows.count - 1].links += more.links
                } else {
                    var row = Row(body)
                    if number != nil { row.title = line[mark].trimmingCharacters(in: .whitespaces) + " " + row.title }
                    rows.append(row)
                }
                return
            }
            if raw.first?.isWhitespace == true, !rows.isEmpty {
                // The bullet goes on.
                let more = AnswerDisplay.inline(line)
                rows[rows.count - 1].detail = [rows[rows.count - 1].detail, more.text].compactMap { $0 }.joined(separator: " ")
                rows[rows.count - 1].links += more.links
                return
            }
            flushRows()
            prose.append(line.hasPrefix(">") ? line.dropFirst().trimmingCharacters(in: .whitespaces) : line)
        }

        mutating func finish() {
            if let lines = code, !lines.isEmpty { add(VoiceDisplayBlock("text", text: lines.joined(separator: "\n"))) }
            flush()
            if let heading { blocks.append(VoiceDisplayBlock("heading", text: heading)) }
        }

        private mutating func name(_ text: String) {
            flush()
            if let heading { blocks.append(VoiceDisplayBlock("heading", text: heading)) }
            heading = text.isEmpty ? nil : text
        }

        private mutating func flush() { flushProse(); flushRows(); flushTable() }

        /// The waiting heading names a list, facts or table itself, and stands above anything else.
        private mutating func add(_ block: VoiceDisplayBlock) {
            var block = block
            if let heading {
                if ["list", "facts", "table"].contains(block.type) { block.title = heading } else {
                    blocks.append(VoiceDisplayBlock("heading", text: heading))
                }
            }
            heading = nil
            blocks.append(block)
        }

        private mutating func flushProse() {
            guard !prose.isEmpty else { return }
            let whole = AnswerDisplay.inline(prose.joined(separator: " "))
            prose = []
            guard !whole.text.isEmpty else { return }
            add(VoiceDisplayBlock("text", text: whole.text))
            // Text can't be tapped; its links can.
            guard !whole.links.isEmpty else { return }
            var list = VoiceDisplayBlock("list")
            list.items = whole.links.map { item($0) }
            blocks.append(list)
        }

        private func item(_ link: Link) -> VoiceDisplayBlock.Item {
            var item = VoiceDisplayBlock.Item(title: AnswerDisplay.capitalized(link.label))
            item.link = link.url
            return item
        }

        private mutating func flushRows() {
            guard !rows.isEmpty else { return }
            let isFacts = rows.count > 1 && rows.allSatisfy { $0.isNamed && $0.links.isEmpty && ($0.detail.map { $0.count <= 40 } ?? false) }
            var items: [VoiceDisplayBlock.Item] = []
            for row in rows {
                var item = VoiceDisplayBlock.Item(title: row.title, trailing: isFacts ? row.detail : nil, detail: isFacts ? nil : row.detail)
                item.link = row.links.first?.url
                items.append(item)
                items += row.links.dropFirst().map { self.item($0) }
            }
            rows = []
            for start in stride(from: 0, to: items.count, by: AnswerDisplay.maximumItems) {
                var block = VoiceDisplayBlock(isFacts ? "facts" : "list")
                block.items = Array(items[start..<min(start + AnswerDisplay.maximumItems, items.count)])
                add(block)
            }
        }

        private mutating func flushTable() {
            guard let columns = table.first else { return }
            var block = VoiceDisplayBlock("table")
            block.columns = columns
            block.rows = table.dropFirst().map { row in
                Array(row.prefix(columns.count)) + Array(repeating: "", count: max(0, columns.count - row.count))
            }
            table = []
            add(block)
        }
    }
}
