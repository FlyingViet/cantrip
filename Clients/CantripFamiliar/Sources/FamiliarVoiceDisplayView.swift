import SwiftUI

/// Draws one display in the Daylight style: the weather, the timers or a verified card with their own
/// views, everything else from general blocks. Used full width on iPhone and as the large pane on the Duo.
struct FamiliarVoiceDisplayView: View {
    let display: FamiliarVoiceDisplay
    @ObservedObject var displays: FamiliarVoiceDisplays
    let remote: CantripRemoteModel
    let width: CGFloat
    /// The unfolded pane shows the title in its header.
    var showsTitle = true
    /// Says something for the user.
    let say: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        ScrollViewReader { proxy in
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    if showsTitle { title(p) }
                    content(p)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 14)
                .frame(maxWidth: 760)
                .frame(maxWidth: .infinity)
            }
            .onChange(of: display.step) { _, _ in
                withAnimation(reduceMotion ? nil : .easeInOut(duration: 0.25)) { showStep(proxy) }
            }
            // Coming back to a recipe lands on the step it was left at, once its rows have a height, and a
            // timer growing inside the current step keeps it in view. A new recipe starts at its top.
            .onScrollGeometryChange(for: CGFloat.self) { $0.contentSize.height } action: { _, height in
                if height > 0, (display.step ?? 0) > 0 { showStep(proxy) }
            }
            // The page fades out under the header instead of being cut by it.
            .mask {
                VStack(spacing: 0) {
                    LinearGradient(colors: [.clear, .black], startPoint: .top, endPoint: .bottom).frame(height: 12)
                    Color.black
                }
                .ignoresSafeArea(edges: .bottom)
            }
        }
        .accessibilityIdentifier("familiar.voice.display.\(display.kind)")
        .onAppear { displays.drawn() }
        .onChange(of: display.complete) { _, _ in displays.drawn() }
    }

    private func showStep(_ proxy: ScrollViewProxy) {
        guard let step = display.step else { return }
        proxy.scrollTo("step-\(step)", anchor: .center)
    }

    private func title(_ p: FamiliarPalette) -> some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 10) {
                Text(display.title).familiarFont(26, .semibold).foregroundStyle(p.ink)
                    .accessibilityAddTraits(.isHeader)
                if !display.complete { ProgressView().controlSize(.small).accessibilityLabel("Still loading") }
            }
            if let subtitle = display.subtitle {
                Text(subtitle).familiarFont(15).foregroundStyle(p.secondary)
            }
        }
    }

    @ViewBuilder
    private func content(_ p: FamiliarPalette) -> some View {
        if display.isTimers {
            FamiliarTimersBoard(timers: displays.timers, width: min(width, 760) - 32)
        } else if display.isLoading {
            FamiliarDisplayLoading()
        } else if let weather = display.weather, weather.isAvailable {
            FamiliarWeatherDisplay(card: weather, focus: display.focus, isWide: width > 440)
        } else if let card = display.card {
            CantripCardPanel(card: card, remote: remote, maxWidth: 760)
        } else {
            ForEach(Array(display.blocks.enumerated()), id: \.offset) { index, block in
                FamiliarBlockView(block: block, step: display.step, isCompact: block.type != "steps" && !display.steps.isEmpty,
                                  remote: remote, timers: displays.timers,
                                  tapStep: { displays.tapStep($0) }, say: say)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("familiar.voice.block.\(index)")
            }
            ForEach(Array(display.cards.enumerated()), id: \.offset) { index, card in
                CantripCardPanel(card: card, remote: remote, maxWidth: 760)
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("familiar.voice.card.\(index)")
            }
        }
    }
}

/// The frame of a display whose contents are on their way.
struct FamiliarDisplayLoading: View {
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        VStack(alignment: .leading, spacing: 16) {
            ForEach(0..<4, id: \.self) { row in
                HStack(spacing: 12) {
                    Circle().fill(p.rule).frame(width: 30, height: 30)
                    VStack(alignment: .leading, spacing: 7) {
                        Capsule().fill(p.rule).frame(maxWidth: row.isMultiple(of: 2) ? 260 : 200).frame(height: 12)
                        Capsule().fill(p.rule).frame(maxWidth: row.isMultiple(of: 2) ? 140 : 180).frame(height: 10)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .familiarGlass()
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Loading")
        .accessibilityIdentifier("familiar.voice.display.loading")
    }
}

// MARK: - General blocks

struct FamiliarBlockView: View {
    let block: FamiliarVoiceDisplay.Block
    let step: Int?
    /// Beside steps, a list (the ingredients) is reference material: two short columns, not rows.
    let isCompact: Bool
    let remote: CantripRemoteModel
    let timers: FamiliarTimers
    let tapStep: (Int) -> Void
    let say: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        switch block.drawnType {
        case "heading":
            Text(block.text ?? "").familiarFont(20, .semibold).foregroundStyle(p.ink).accessibilityAddTraits(.isHeader)
        case "text":
            Text(block.text ?? "").familiarFont(17).foregroundStyle(p.ink)
                .frame(maxWidth: .infinity, alignment: .leading)
        case "steps": FamiliarStepsBlock(items: block.items, current: step, timers: timers, tap: tapStep)
        case "checklist": titled(p) { FamiliarChecklistBlock(items: block.items) }
        case "facts": titled(p) { facts(p) }
        case "table": titled(p) { FamiliarTableBlock(columns: block.columns, rows: block.rows) }
        case "stat": stat(p)
        case "progress": progress(p)
        case "buttons": buttons(p)
        case "image": if let id = block.imageID { CantripCardImage(imageID: id, label: block.text, remote: remote).clipShape(.rect(cornerRadius: 20)) }
        case "list": titled(p) { if isCompact, !typeSize.isAccessibilitySize { grid(p) } else { list(p) } }
        default:
            Text(block.plain).familiarFont(17).foregroundStyle(p.ink)
                .frame(maxWidth: .infinity, alignment: .leading).familiarGlass()
        }
    }

    private func titled<Body: View>(_ p: FamiliarPalette, @ViewBuilder _ content: () -> Body) -> some View {
        VStack(alignment: .leading, spacing: 10) {
            if let title = block.title {
                Text(title).familiarFont(15, .semibold).foregroundStyle(p.secondary).accessibilityAddTraits(.isHeader)
            }
            content()
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .familiarGlass()
    }

    private func grid(_ p: FamiliarPalette) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: 150), spacing: 16, alignment: .topLeading)], alignment: .leading, spacing: 8) {
            ForEach(Array(block.items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 0) {
                    Text(item.title).familiarFont(16, .medium).foregroundStyle(p.ink)
                    if let more = [item.trailing, item.detail].compactMap({ $0 }).joined(separator: ", ").nonEmpty {
                        Text(more).familiarFont(14).foregroundStyle(p.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func list(_ p: FamiliarPalette) -> some View {
        let hasPhotos = block.items.contains { $0.imageID != nil }
        return VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(block.items.enumerated()), id: \.offset) { index, item in
                if index > 0 { Rectangle().fill(p.rule).frame(height: 1) }
                FamiliarListRow(item: item, hasPhotos: hasPhotos, remote: remote, say: say)
            }
        }
    }

    private func facts(_ p: FamiliarPalette) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            ForEach(Array(block.items.enumerated()), id: \.offset) { _, item in
                VStack(alignment: .leading, spacing: 1) {
                    Text(item.title).familiarFont(14).foregroundStyle(p.secondary)
                    if let value = item.trailing { Text(value).familiarFont(20, .semibold).foregroundStyle(p.ink) }
                    if let detail = item.detail { Text(detail).familiarFont(14).foregroundStyle(p.secondary) }
                }
                .accessibilityElement(children: .combine)
            }
        }
    }

    private func stat(_ p: FamiliarPalette) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(block.text ?? "").familiarFont(48, .semibold).foregroundStyle(p.ink).minimumScaleFactor(0.5).lineLimit(1)
            if let title = block.title { Text(title).familiarFont(17, .medium).foregroundStyle(p.ink) }
            if let detail = block.detail { Text(detail).familiarFont(14).foregroundStyle(p.secondary) }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .familiarGlass()
        .accessibilityElement(children: .combine)
    }

    private func progress(_ p: FamiliarPalette) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text(block.title ?? "Progress").familiarFont(16, .medium).foregroundStyle(p.ink)
                Spacer()
                Text(block.fraction ?? 0, format: .percent.precision(.fractionLength(0)))
                    .familiarFont(16, .semibold).foregroundStyle(p.accent)
            }
            ProgressView(value: block.fraction ?? 0).tint(p.accent)
        }
        .familiarGlass()
        .accessibilityElement(children: .combine)
    }

    private func buttons(_ p: FamiliarPalette) -> some View {
        LazyVGrid(columns: [GridItem(.adaptive(minimum: typeSize.isAccessibilitySize ? 280 : 150), spacing: 10)], spacing: 10) {
            ForEach(Array(block.buttons.enumerated()), id: \.offset) { _, button in
                Button { say(button.say) } label: {
                    Text(button.label).familiarFont(16, .semibold).foregroundStyle(p.accent)
                        .frame(maxWidth: .infinity, minHeight: 48)
                        .background(p.accent.opacity(0.14), in: Capsule())
                }
                .buttonStyle(.plain)
                .accessibilityHint("Says “\(button.say)”")
            }
        }
    }
}

private extension String {
    var nonEmpty: String? { isEmpty ? nil : self }
}

/// Numbered steps with the one being followed raised. A tap on any step moves there.
struct FamiliarStepsBlock: View {
    let items: [FamiliarVoiceDisplay.Item]
    let current: Int?
    let timers: FamiliarTimers
    let tap: (Int) -> Void
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                row(index, item, p).id("step-\(index)")
            }
        }
    }

    private func row(_ index: Int, _ item: FamiliarVoiceDisplay.Item, _ p: FamiliarPalette) -> some View {
        let isCurrent = index == current
        let isDone = current.map { index < $0 } ?? false
        return HStack(alignment: .top, spacing: 14) {
            ZStack {
                Circle().fill(isCurrent ? p.accent : p.rule)
                if isDone {
                    Image(systemName: "checkmark").font(.system(size: 13, weight: .bold)).foregroundStyle(p.secondary)
                } else {
                    Text("\(index + 1)").font(.system(size: 15, weight: .bold, design: .rounded)).foregroundStyle(isCurrent ? p.onAccent : p.ink)
                }
            }
            .frame(width: 32, height: 32)
            .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 14) {
                Text(item.title)
                    .familiarFont(isCurrent ? 21 : 17, isCurrent ? .semibold : .regular)
                    .foregroundStyle(isCurrent ? p.ink : p.secondary)
                    .frame(maxWidth: .infinity, minHeight: 32, alignment: .leading)
                if let detail = item.detail { Text(detail).familiarFont(15).foregroundStyle(p.secondary) }
                if let seconds = item.seconds {
                    FamiliarStepTimer(index: index, name: item.timerName ?? "Step \(index + 1)", seconds: seconds, isCurrent: isCurrent, timers: timers)
                }
            }
        }
        .padding(14)
        .background {
            if isCurrent {
                RoundedRectangle(cornerRadius: 24, style: .continuous).fill(.regularMaterial)
                    .overlay(RoundedRectangle(cornerRadius: 24, style: .continuous).strokeBorder(p.accent.opacity(0.7), lineWidth: 2))
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { tap(index) }
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Step \(index + 1) of \(items.count)" + (isCurrent ? ", current step" : isDone ? ", done" : ""))
        .accessibilityAddTraits(isCurrent ? [.isButton, .isSelected] : .isButton)
        .accessibilityAction { tap(index) }
        .accessibilityIdentifier(isCurrent ? "familiar.voice.step.current" : "familiar.voice.step.\(index + 1)")
    }
}

/// The timer a step offers, or that timer once it is counting.
private struct FamiliarStepTimer: View {
    let index: Int
    let name: String
    let seconds: Int
    let isCurrent: Bool
    @ObservedObject var timers: FamiliarTimers
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        if let timer = timers.timers.first(where: { $0.name == name && $0.duration == seconds }) {
            FamiliarTimerChip(timer: timer, timers: timers)
        } else {
            Button { timers.start(name: name, seconds: seconds) } label: {
                Label("Start \(FamiliarTimer.adjective(seconds)) timer", systemImage: "timer")
                    .familiarFont(15, .semibold)
                    .foregroundStyle(isCurrent ? p.onAccent : p.accent)
                    .padding(.horizontal, 14)
                    .frame(minHeight: 44)
                    .background(isCurrent ? p.accent : p.accent.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .accessibilityIdentifier("familiar.voice.step.timer.\(index + 1)")
        }
    }
}

private struct FamiliarChecklistBlock: View {
    let items: [FamiliarVoiceDisplay.Item]
    @State private var checked: Set<Int> = []
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        VStack(alignment: .leading, spacing: 2) {
            ForEach(Array(items.enumerated()), id: \.offset) { index, item in
                let isOn = checked.contains(index)
                Button { if isOn { checked.remove(index) } else { checked.insert(index) } } label: {
                    HStack(spacing: 12) {
                        Image(systemName: isOn ? "checkmark.circle.fill" : "circle").font(.system(size: 22))
                            .foregroundStyle(isOn ? p.good : p.secondary)
                        Text(item.title).familiarFont(17, .medium).foregroundStyle(isOn ? p.secondary : p.ink)
                            .strikethrough(isOn).multilineTextAlignment(.leading)
                        Spacer(minLength: 8)
                        if let trailing = item.trailing { Text(trailing).familiarFont(15).foregroundStyle(p.secondary) }
                    }
                    .frame(minHeight: 44)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .accessibilityAddTraits(isOn ? .isSelected : [])
            }
        }
    }
}

private struct FamiliarTableBlock: View {
    let columns: [String]
    let rows: [[String]]
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        if typeSize.isAccessibilitySize {
            // Too narrow for columns: each row reads as its own small list.
            VStack(alignment: .leading, spacing: 16) {
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    VStack(alignment: .leading, spacing: 4) {
                        ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                            Text(columns.indices.contains(index) && index > 0 ? "\(columns[index]): \(cell)" : cell)
                                .familiarFont(17, index == 0 ? .semibold : .regular).foregroundStyle(p.ink)
                        }
                    }
                }
            }
        } else {
            Grid(alignment: .topLeading, horizontalSpacing: 14, verticalSpacing: 10) {
                if !columns.isEmpty {
                    GridRow {
                        ForEach(Array(columns.enumerated()), id: \.offset) { _, name in
                            Text(name).familiarFont(14, .semibold).foregroundStyle(p.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                ForEach(Array(rows.enumerated()), id: \.offset) { _, row in
                    Rectangle().fill(p.rule).frame(height: 1).gridCellUnsizedAxes(.horizontal)
                    GridRow {
                        ForEach(Array(row.enumerated()), id: \.offset) { index, cell in
                            Text(cell).familiarFont(16, index == 0 ? .semibold : .regular).foregroundStyle(p.ink)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
            }
        }
    }
}

/// One thing in a list: its photo when it has one, its price or value, and its button. The button says
/// its words in the call, so it does exactly what asking for it would.
struct FamiliarListRow: View {
    let item: FamiliarVoiceDisplay.Item
    let hasPhotos: Bool
    let remote: CantripRemoteModel
    let say: (String) -> Void
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        if let link = item.link, item.say == nil {
            Link(destination: link) { row.contentShape(Rectangle()) }
                .buttonStyle(.plain)
                .accessibilityHint("Opens \(link.host() ?? "the web page")")
                .accessibilityIdentifier("familiar.voice.link")
        } else {
            row
        }
    }

    /// Times and prices stand out in a sentence, where the eye looks for them.
    static func emphasized(_ detail: String) -> AttributedString {
        var text = AttributedString(detail)
        let figure = /(?:about |around |from )?(?:[$€£]\d[\d,]*(?:\.\d+)?|\d{1,2}(?::\d{2})? ?[AP](?:\.M\.|M\b))/.ignoresCase()
        for match in detail.matches(of: figure) {
            guard let start = AttributedString.Index(match.range.lowerBound, within: text),
                  let end = AttributedString.Index(match.range.upperBound, within: text) else { continue }
            text[start..<end].inlinePresentationIntent = .stronglyEmphasized
        }
        return text
    }

    @ViewBuilder private var row: some View {
        let p = FamiliarPalette.of(scheme)
        let layout = typeSize.isAccessibilitySize ? AnyLayout(VStackLayout(alignment: .leading, spacing: 8))
            : AnyLayout(HStackLayout(alignment: hasPhotos || item.say != nil ? .center : .firstTextBaseline, spacing: 12))
        layout {
            HStack(alignment: hasPhotos ? .center : .firstTextBaseline, spacing: 12) {
                if hasPhotos { FamiliarThumbnail(imageID: item.imageID, remote: remote) }
                VStack(alignment: .leading, spacing: 2) {
                    (item.link == nil ? Text(item.title)
                        : Text("\(item.title) \(Text(Image(systemName: "arrow.up.right")).font(.system(size: 12, weight: .semibold)))"))
                        .familiarFont(17, .medium).foregroundStyle(item.link == nil ? p.ink : p.accent)
                        .multilineTextAlignment(.leading)
                    if let badge = item.badge {
                        Text(badge).familiarFont(13, .semibold).foregroundStyle(p.accent)
                    }
                    if let detail = item.detail {
                        Text(Self.emphasized(detail)).familiarFont(item.say == nil ? 15 : 14).foregroundStyle(p.secondary)
                            .multilineTextAlignment(.leading).lineLimit(item.say == nil ? nil : 2)
                    }
                }
            }
            .accessibilityElement(children: .combine)
            if !typeSize.isAccessibilitySize { Spacer(minLength: 0) }
            VStack(alignment: typeSize.isAccessibilitySize ? .leading : .trailing, spacing: 2) {
                if let trailing = item.trailing {
                    Text(trailing).familiarFont(16, .semibold).foregroundStyle(p.ink).multilineTextAlignment(.trailing)
                }
                if let words = item.say {
                    Button { say(words) } label: {
                        Text(item.action ?? "Choose").familiarFont(15, .semibold).foregroundStyle(p.accent)
                            .padding(.horizontal, 14)
                            .frame(minHeight: 34)
                            .background(p.accent.opacity(0.14), in: Capsule())
                            .frame(minWidth: 44, minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .accessibilityLabel(words)
                }
            }
            .fixedSize(horizontal: !typeSize.isAccessibilitySize, vertical: false)
        }
        .padding(.vertical, item.say == nil ? 10 : 8)
        .frame(minHeight: 44)
    }
}

/// A small square photo the Mac cached. The space is kept while it loads, or when there is none.
private struct FamiliarThumbnail: View {
    let imageID: String?
    let remote: CantripRemoteModel
    @State private var image: UIImage?
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        ZStack {
            p.rule
            if let image {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                Image(systemName: "photo").font(.system(size: 18)).foregroundStyle(p.secondary)
            }
        }
        .frame(width: 68, height: 68)
        .clipShape(.rect(cornerRadius: 14))
        .accessibilityHidden(true)
        .task(id: imageID) {
            guard let imageID else { return }
            image = try? await remote.linkPreviewImage(id: imageID)
        }
    }
}

// MARK: - Weather

/// A forecast symbol in the palette's own colours. The system's multicolour clouds and moons are white,
/// so they vanish on a light card.
private struct FamiliarWeatherSymbol: View {
    let name: String
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        let cloud = scheme == .dark ? Color.white : Color(familiarHex: 0x5B6B8C)
        let image = Image(systemName: name)
        // Palette layers follow the symbol's own order: the cloud first, then what is behind or under it.
        if name.hasPrefix("cloud.sun.rain") {
            image.symbolRenderingMode(.palette).foregroundStyle(cloud, p.attention, p.calm)
        } else if name.hasPrefix("cloud.sun") {
            image.symbolRenderingMode(.palette).foregroundStyle(cloud, p.attention)
        } else if name.hasPrefix("cloud.") {
            image.symbolRenderingMode(.palette).foregroundStyle(cloud, p.calm)
        } else if name.hasPrefix("sun") {
            image.foregroundStyle(p.attention)
        } else if name.hasPrefix("moon") {
            image.foregroundStyle(p.calm)
        } else {
            image.foregroundStyle(cloud)
        }
    }
}

/// The Mac's verified forecast, large. Every number is the weather tool's own.
struct FamiliarWeatherDisplay: View {
    let card: CantripWeatherCard
    /// "now", "tomorrow" or "week": what was asked, so that part leads.
    let focus: String?
    let isWide: Bool
    @Environment(\.colorScheme) private var scheme
    @Environment(\.dynamicTypeSize) private var typeSize

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        VStack(alignment: .leading, spacing: 14) {
            if focus == "week" {
                days(p); now(p); hours(p)
            } else {
                if focus == "tomorrow", card.daily.count > 1 { day(card.daily[1], p) } else { now(p) }
                if focus != "tomorrow" { hours(p) }
                days(p)
            }
            Link(card.attribution, destination: card.attributionURL)
                .familiarFont(12).foregroundStyle(p.secondary)
                .frame(minHeight: 32)
        }
    }

    @ViewBuilder
    private func now(_ p: FamiliarPalette) -> some View {
        if let current = card.current {
            hero(symbol: current.symbol, value: "\(current.temperature)°", title: current.condition, detail: card.detailLine, p)
                .accessibilityLabel("Now \(current.temperature) \(CantripWeatherCard.unitName(card.unit)), \(current.condition). \(card.detailLine)")
                .accessibilityIdentifier("familiar.weather.now")
        }
    }

    private func day(_ day: CantripWeatherCard.Day, _ p: FamiliarPalette) -> some View {
        hero(symbol: day.symbol, value: "\(day.high)°", title: "\(day.label): \(day.condition)",
             detail: ["Low \(day.low)°", CantripWeatherCard.chanceText(day.precipitationChance).map { "\($0) precip." }]
                .compactMap { $0 }.joined(separator: " · "), p)
            .accessibilityLabel(card.spokenDay(day))
    }

    private func hero(symbol: String, value: String, title: String, detail: String, _ p: FamiliarPalette) -> some View {
        HStack(alignment: .center, spacing: 18) {
            Text(value).familiarFont(isWide ? 104 : 84, .medium).foregroundStyle(p.ink).lineLimit(1).minimumScaleFactor(0.6)
            VStack(alignment: .leading, spacing: 4) {
                FamiliarWeatherSymbol(name: symbol).font(.system(size: isWide ? 44 : 36)).accessibilityHidden(true)
                Text(title).familiarFont(20, .semibold).foregroundStyle(p.ink)
                if !detail.isEmpty {
                    // One line, or a line per part: a wrapped line would end in a stray dot.
                    ViewThatFits(in: .horizontal) {
                        Text(detail).lineLimit(1)
                        Text(detail.replacingOccurrences(of: " · ", with: "\n"))
                    }
                    .familiarFont(15).foregroundStyle(p.secondary)
                }
            }
            Spacer(minLength: 0)
        }
        .familiarGlass()
        .accessibilityElement(children: .ignore)
    }

    @ViewBuilder
    private func hours(_ p: FamiliarPalette) -> some View {
        if !card.hourly.isEmpty {
            let hasRain = card.hourly.contains { CantripWeatherCard.chanceText($0.precipitationChance) != nil }
            ScrollView(.horizontal) {
                HStack(spacing: 18) {
                    ForEach(Array(card.hourly.enumerated()), id: \.offset) { _, hour in
                        VStack(spacing: 6) {
                            Text(hour.label).familiarFont(13).foregroundStyle(p.secondary)
                            FamiliarWeatherSymbol(name: hour.symbol).font(.system(size: 20)).frame(height: 24)
                            Text("\(hour.temperature)°").familiarFont(17, .semibold).foregroundStyle(p.ink)
                            if hasRain {
                                Text(CantripWeatherCard.chanceText(hour.precipitationChance) ?? " ")
                                    .familiarFont(12, .medium).foregroundStyle(p.calm)
                            }
                        }
                        .accessibilityElement(children: .ignore)
                        .accessibilityLabel(card.spokenHour(hour))
                    }
                }
                .padding(.horizontal, 16)
            }
            .scrollIndicators(.hidden)
            .padding(.vertical, 14)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 26, style: .continuous))
        }
    }

    @ViewBuilder
    private func days(_ p: FamiliarPalette) -> some View {
        if !card.daily.isEmpty {
            VStack(spacing: 0) {
                ForEach(Array(card.daily.enumerated()), id: \.offset) { index, day in
                    if index > 0 { Rectangle().fill(p.rule).frame(height: 1) }
                    HStack(spacing: 10) {
                        Text(day.label).familiarFont(16, .medium).foregroundStyle(p.ink)
                            .frame(width: typeSize.isAccessibilitySize ? nil : 62, alignment: .leading)
                        FamiliarWeatherSymbol(name: day.symbol).font(.system(size: 18)).frame(width: 26)
                        Text(CantripWeatherCard.chanceText(day.precipitationChance) ?? "").familiarFont(13, .medium)
                            .foregroundStyle(p.calm).frame(width: typeSize.isAccessibilitySize ? nil : 36, alignment: .leading)
                        Text("\(day.low)°").familiarFont(16).foregroundStyle(p.secondary).frame(minWidth: 34, alignment: .trailing)
                        if !typeSize.isAccessibilitySize { bar(card.range(of: day), p).frame(height: 6) } else { Spacer(minLength: 0) }
                        Text("\(day.high)°").familiarFont(16, .semibold).foregroundStyle(p.ink).frame(minWidth: 34, alignment: .trailing)
                    }
                    .frame(minHeight: 44)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel(card.spokenDay(day))
                }
            }
            .familiarGlass()
        }
    }

    private func bar(_ range: ClosedRange<Double>, _ p: FamiliarPalette) -> some View {
        GeometryReader { geo in
            Capsule().fill(p.rule)
            Capsule().fill(LinearGradient(colors: [p.calm, p.attention], startPoint: .leading, endPoint: .trailing))
                .frame(width: max(6, geo.size.width * (range.upperBound - range.lowerBound)))
                .offset(x: geo.size.width * range.lowerBound)
        }
        .accessibilityHidden(true)
    }
}
