import SwiftUI

// Native SwiftUI Watch Surface ("Watch Micro-Space") renderer for watchOS.
// Renders every declarative WatchSurface block with watchOS HIG hierarchy, large thumb-friendly
// tap targets, Digital Crown scroll friendliness, crisp dark-mode contrast, and zero layout clipping.

struct WatchSurfaceCardView: View {
    let surface: WatchSurface
    let isBusy: Bool
    let onApprove: (String) -> Void
    let onDeny: (String) -> Void
    let onSelectChoice: (String, String, String?) -> Void
    let onToggle: (String, String, String, Bool) -> Void
    let onStep: (String, String, String, Double) -> Void
    let onInvokeAction: (String, String) -> Void
    let onDismiss: (String) -> Void
    let onVoiceReply: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: surface.kind == "approval" ? 6 : 8) {
            if !isPureWeatherCard {
                surfaceHeader
            }

            ForEach(Array(surface.blocks.enumerated()), id: \.offset) { _, block in
                WatchSurfaceBlockView(
                    surface: surface,
                    block: block,
                    isBusy: isBusy,
                    onApprove: onApprove,
                    onDeny: onDeny,
                    onSelectChoice: onSelectChoice,
                    onToggle: onToggle,
                    onStep: onStep,
                    onInvokeAction: onInvokeAction,
                    onVoiceReply: onVoiceReply
                )
            }

            if let source = surface.source, !isPureWeatherCard, surface.kind != "approval" {
                HStack(spacing: 4) {
                    if let name = source.name, !name.isEmpty {
                        Text(name)
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                    }
                    Spacer(minLength: 4)
                    if surface.effectiveStatus != "active" {
                        WatchStatusPill(status: surface.effectiveStatus)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(isPureWeatherCard ? 0 : (surface.kind == "approval" ? 8 : 10))
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(cardBackground)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(borderColor, lineWidth: surface.isPendingApprovalOrQuestion ? 1.5 : 0.75)
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel(surface.title)
    }

    private var isPureWeatherCard: Bool {
        surface.kind == "weather" && surface.blocks.count == 1 && surface.blocks.first?.type == "weather"
    }

    private var surfaceHeader: some View {
        HStack(alignment: .top, spacing: 6) {
            if let symbol = surface.symbol, !symbol.isEmpty {
                Image(systemName: symbol)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(WatchSurfaceTone.color(for: surface.accent))
                    .frame(width: 18, height: 18)
                    .padding(.top, 1)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(surface.title)
                    .font(.footnote.weight(.bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
                if let subtitle = surface.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(surface.kind == "approval" ? 1 : nil)
                        .minimumScaleFactor(surface.kind == "approval" ? 0.82 : 1.0)
                        .fixedSize(horizontal: false, vertical: surface.kind != "approval")
                }
            }
            Spacer(minLength: 4)
            if !surface.isPendingApprovalOrQuestion {
                Button {
                    onDismiss(surface.id)
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 22, height: 22)
                        .background(Color.white.opacity(0.08), in: Circle())
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss \(surface.title)")
            }
        }
    }

    @ViewBuilder
    private var cardBackground: some View {
        if isPureWeatherCard {
            Color.clear
        } else if surface.kind == "approval", surface.isActive {
            LinearGradient(
                colors: [Color(red: 0.24, green: 0.16, blue: 0.06), Color(red: 0.13, green: 0.10, blue: 0.08)],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        } else {
            Color.white.opacity(0.09)
        }
    }

    private var borderColor: Color {
        if surface.kind == "approval", surface.isActive {
            return Color.orange.opacity(0.75)
        }
        if surface.kind == "question", surface.isActive {
            return Color.cantripAccent.opacity(0.70)
        }
        return Color.white.opacity(0.12)
    }
}

// MARK: - Block Dispatcher

struct WatchSurfaceBlockView: View {
    let surface: WatchSurface
    let block: WatchSurface.Block
    let isBusy: Bool
    let onApprove: (String) -> Void
    let onDeny: (String) -> Void
    let onSelectChoice: (String, String, String?) -> Void
    let onToggle: (String, String, String, Bool) -> Void
    let onStep: (String, String, String, Double) -> Void
    let onInvokeAction: (String, String) -> Void
    let onVoiceReply: () -> Void

    var body: some View {
        switch block.type {
        case "header":
            headerBlock
        case "text":
            textBlock
        case "notice":
            noticeBlock
        case "approval":
            WatchApprovalBlockView(
                surface: surface,
                block: block,
                isBusy: isBusy,
                onApprove: onApprove,
                onDeny: onDeny
            )
        case "choices":
            WatchChoicesBlockView(
                surface: surface,
                block: block,
                isBusy: isBusy,
                onSelectChoice: onSelectChoice,
                onVoiceReply: onVoiceReply
            )
        case "weather":
            if let weather = block.weather {
                WatchWeatherCardView(weather: weather)
            }
        case "places":
            WatchPlacesBlockView(surfaceID: surface.id, block: block, onInvokeAction: onInvokeAction)
        case "stat":
            WatchStatBlockView(block: block)
        case "keyValue":
            WatchKeyValueBlockView(block: block)
        case "list":
            WatchListBlockView(surfaceID: surface.id, block: block, onInvokeAction: onInvokeAction)
        case "badges":
            WatchBadgesBlockView(badges: block.badges ?? [])
        case "progress":
            WatchProgressBlockView(block: block)
        case "timer":
            WatchTimerBlockView(block: block)
        case "toggle":
            WatchToggleBlockView(surface: surface, block: block, isBusy: isBusy, onToggle: onToggle)
        case "checklist":
            WatchChecklistBlockView(surface: surface, block: block, isBusy: isBusy, onToggle: onToggle)
        case "stepper":
            WatchStepperBlockView(surface: surface, block: block, isBusy: isBusy, onStep: onStep)
        case "actions":
            WatchActionsBlockView(surfaceID: surface.id, block: block, isBusy: isBusy, onInvokeAction: onInvokeAction)
        default:
            if let fallback = block.text ?? block.title, !fallback.isEmpty {
                Text(fallback)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var headerBlock: some View {
        VStack(alignment: .leading, spacing: 2) {
            if let title = block.title, !title.isEmpty {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.primary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if let subtitle = block.subtitle, !subtitle.isEmpty {
                Text(subtitle)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var textBlock: some View {
        Text(block.text ?? "")
            .font(.caption)
            .foregroundStyle(.primary)
            .fixedSize(horizontal: false, vertical: true)
    }

    private var noticeBlock: some View {
        let tint = WatchSurfaceTone.color(for: block.tone ?? "info")
        return HStack(alignment: .top, spacing: 6) {
            Image(systemName: block.symbol ?? "info.circle.fill")
                .font(.caption)
                .foregroundStyle(tint)
                .padding(.top, 1)
            VStack(alignment: .leading, spacing: 2) {
                if let title = block.title, !title.isEmpty {
                    Text(title)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(tint)
                        .fixedSize(horizontal: false, vertical: true)
                }
                if let text = block.text, !text.isEmpty {
                    Text(text)
                        .font(.caption2)
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Approval Block (Approve / Deny with Expiry & Lock State)

struct WatchApprovalBlockView: View {
    let surface: WatchSurface
    let block: WatchSurface.Block
    let isBusy: Bool
    let onApprove: (String) -> Void
    let onDeny: (String) -> Void

    private var resolved: String? {
        if let state = block.resolvedState, !state.isEmpty { return state }
        let eff = surface.effectiveStatus
        return eff == "active" ? nil : eff
    }

    private var requestID: String? { block.requestId }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let detail = block.detail, !detail.isEmpty {
                Text(detail)
                    .font(.system(size: 10, design: looksLikeCommand(detail) ? .monospaced : .default))
                    .foregroundStyle(.primary.opacity(0.90))
                    .lineLimit(2)
                    .minimumScaleFactor(0.88)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 3)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.black.opacity(0.32), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
            }

            if let resolved {
                WatchResolvedBanner(status: resolved, detail: surface.statusDetail)
            } else if let requestID {
                HStack(spacing: 6) {
                    Button(role: .destructive) {
                        onDeny(requestID)
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "xmark")
                                .font(.caption2.weight(.bold))
                            Text(block.denyLabel ?? "Deny")
                                .font(.caption.weight(.bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                    .disabled(isBusy)
                    .accessibilityLabel("Deny \(surface.title)")

                    Button {
                        onApprove(requestID)
                    } label: {
                        HStack(spacing: 3) {
                            if isBusy {
                                ProgressView().controlSize(.mini)
                            } else {
                                Image(systemName: "checkmark")
                                    .font(.caption2.weight(.bold))
                            }
                            Text(block.approveLabel ?? "Approve")
                                .font(.caption.weight(.bold))
                                .lineLimit(1)
                                .minimumScaleFactor(0.8)
                        }
                        .frame(maxWidth: .infinity, minHeight: 32)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .disabled(isBusy)
                    .accessibilityLabel("Approve \(surface.title)")
                }

                if let expiresAt = block.expiresAt ?? surface.expiresAt {
                    let target = Date(timeIntervalSince1970: expiresAt)
                    if target > Date() {
                        HStack(spacing: 4) {
                            Image(systemName: "clock")
                                .font(.system(size: 10))
                            Text("Expires in ")
                                .font(.system(size: 10))
                            Text(target, style: .timer)
                                .font(.system(size: 10, weight: .semibold).monospacedDigit())
                        }
                        .foregroundStyle(.orange.opacity(0.88))
                    }
                }
            }
        }
    }

    private func looksLikeCommand(_ text: String) -> Bool {
        text.contains("/") || text.contains("--") || text.contains("git ") || text.contains("sudo ")
    }
}

// MARK: - Choices Block (ask_user / Interactive Options)

struct WatchChoicesBlockView: View {
    let surface: WatchSurface
    let block: WatchSurface.Block
    let isBusy: Bool
    let onSelectChoice: (String, String, String?) -> Void
    let onVoiceReply: () -> Void

    private var resolved: String? {
        if let state = block.resolvedState, !state.isEmpty { return state }
        let eff = surface.effectiveStatus
        return eff == "active" ? nil : eff
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            if let resolved {
                WatchResolvedBanner(status: resolved, detail: surface.statusDetail)
            } else {
                ForEach(block.options ?? []) { option in
                    Button {
                        onSelectChoice(surface.id, option.id, block.requestId)
                    } label: {
                        HStack(spacing: 6) {
                            if let symbol = option.symbol, !symbol.isEmpty {
                                Image(systemName: symbol)
                                    .font(.caption)
                                    .foregroundStyle(WatchSurfaceTone.color(for: option.tone ?? "accent"))
                            }
                            VStack(alignment: .leading, spacing: 1) {
                                Text(option.label)
                                    .font(.footnote.weight(.semibold))
                                    .foregroundStyle(.primary)
                                    .multilineTextAlignment(.leading)
                                    .fixedSize(horizontal: false, vertical: true)
                                if let sub = option.subtitle, !sub.isEmpty {
                                    Text(sub)
                                        .font(.system(size: 10))
                                        .foregroundStyle(.secondary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                            Spacer(minLength: 4)
                            if block.selectedOptionId == option.id {
                                Image(systemName: "checkmark.circle.fill")
                                    .foregroundStyle(.green)
                            } else {
                                Image(systemName: "chevron.right")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.horizontal, 8)
                        .padding(.vertical, 8)
                        .frame(maxWidth: .infinity, minHeight: 38, alignment: .leading)
                        .background(Color.white.opacity(0.11), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
                    }
                    .buttonStyle(.plain)
                    .disabled(isBusy)
                }

                if block.allowsVoiceReply == true {
                    Button {
                        onVoiceReply()
                    } label: {
                        Label("Reply by Voice", systemImage: "mic.fill")
                            .font(.caption.weight(.semibold))
                            .frame(maxWidth: .infinity, minHeight: 34)
                    }
                    .buttonStyle(.bordered)
                    .tint(.cantripAccent)
                }
            }
        }
    }
}

// MARK: - Rich Native Weather Card (Open-Meteo Grounded)

struct WatchWeatherCardView: View {
    let weather: WatchSurface.WeatherPayload

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top Hero Row
            HStack(alignment: .top, spacing: 4) {
                VStack(alignment: .leading, spacing: 1.5) {
                    Text(weather.place)
                        .font(.system(size: 12, weight: .bold))
                        .foregroundStyle(.white)
                        .lineLimit(1)
                        .minimumScaleFactor(0.72)
                    if let condition = weather.condition {
                        Text(condition)
                            .font(.system(size: 10.5, weight: .medium))
                            .foregroundStyle(.white.opacity(0.86))
                            .lineLimit(1)
                            .minimumScaleFactor(0.8)
                    }
                    if let high = weather.high, let low = weather.low {
                        Text("H:\(high)°  L:\(low)°")
                            .font(.system(size: 9.5, weight: .semibold).monospacedDigit())
                            .foregroundStyle(.white.opacity(0.82))
                            .lineLimit(1)
                    }
                }
                Spacer(minLength: 2)
                if let temp = weather.currentTemp {
                    VStack(alignment: .trailing, spacing: 1) {
                        HStack(spacing: 2) {
                            Image(systemName: weather.symbol ?? "cloud.sun.fill")
                                .symbolRenderingMode(.multicolor)
                                .font(.footnote)
                            Text("\(temp)°")
                                .font(.system(size: 22, weight: .bold, design: .rounded).monospacedDigit())
                                .foregroundStyle(.white)
                                .minimumScaleFactor(0.75)
                                .lineLimit(1)
                        }
                        if let feels = weather.feelsLike, abs(feels - temp) >= 3 {
                            Text("Feels \(feels)°")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.white.opacity(0.78))
                                .lineLimit(1)
                        }
                    }
                }
            }

            if let unavailable = weather.unavailable {
                Text(unavailable)
                    .font(.caption2)
                    .foregroundStyle(.white.opacity(0.85))
                    .fixedSize(horizontal: false, vertical: true)
            } else {
                // Hourly Forecast Strip
                if !weather.hourly.isEmpty {
                    ScrollView(.horizontal, showsIndicators: false) {
                        HStack(spacing: 10) {
                            ForEach(weather.hourly.prefix(8)) { hour in
                                VStack(spacing: 3) {
                                    Text(hour.label)
                                        .font(.system(size: 10, weight: .medium))
                                        .foregroundStyle(.white.opacity(0.78))
                                    Image(systemName: hour.symbol)
                                        .symbolRenderingMode(.multicolor)
                                        .font(.caption)
                                        .frame(height: 16)
                                    Text("\(hour.temperature)°")
                                        .font(.caption2.weight(.bold).monospacedDigit())
                                        .foregroundStyle(.white)
                                    if let chance = hour.precipitationChance, chance >= 15 {
                                        Text("\(chance)%")
                                            .font(.system(size: 9, weight: .semibold).monospacedDigit())
                                            .foregroundStyle(Color(red: 0.62, green: 0.88, blue: 1.0))
                                    }
                                }
                                .frame(minWidth: 34)
                            }
                        }
                        .padding(.vertical, 6)
                        .padding(.horizontal, 4)
                    }
                    .background(Color.black.opacity(0.18), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }

                // Multi-Day Forecast with Temperature Range Bars
                if !weather.daily.isEmpty {
                    VStack(spacing: 5) {
                        ForEach(weather.daily.prefix(5)) { day in
                            HStack(spacing: 5) {
                                Text(day.label)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(.white)
                                    .frame(width: 36, alignment: .leading)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.8)
                                Image(systemName: day.symbol)
                                    .symbolRenderingMode(.multicolor)
                                    .font(.caption2)
                                    .frame(width: 16)
                                Text("\(day.low)°")
                                    .font(.system(size: 11, weight: .medium).monospacedDigit())
                                    .foregroundStyle(.white.opacity(0.72))
                                    .frame(width: 24, alignment: .trailing)
                                WatchWeatherRangeBar(range: weather.temperatureRange(for: day))
                                    .frame(height: 4)
                                Text("\(day.high)°")
                                    .font(.system(size: 11, weight: .bold).monospacedDigit())
                                    .foregroundStyle(.white)
                                    .frame(width: 24, alignment: .trailing)
                            }
                        }
                    }
                    .padding(.top, 2)
                }
            }

            HStack {
                if let note = weather.placeNote, !note.isEmpty {
                    Label(note, systemImage: "location.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.white.opacity(0.72))
                        .lineLimit(1)
                }
                Spacer(minLength: 4)
                Text("Open-Meteo")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.white.opacity(0.68))
            }
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(skyGradient)
    }

    private var skyGradient: LinearGradient {
        let code = weather.conditionCode ?? 0
        let colors: [Color]
        if !weather.isDay {
            colors = [Color(red: 0.08, green: 0.13, blue: 0.30), Color(red: 0.17, green: 0.14, blue: 0.38)]
        } else if [61, 63, 65, 80, 81, 82, 95, 96, 99].contains(code) {
            colors = [Color(red: 0.16, green: 0.25, blue: 0.38), Color(red: 0.10, green: 0.17, blue: 0.27)]
        } else if [71, 73, 75, 77, 85, 86].contains(code) {
            colors = [Color(red: 0.28, green: 0.44, blue: 0.62), Color(red: 0.18, green: 0.30, blue: 0.46)]
        } else if code <= 2 {
            colors = [Color(red: 0.11, green: 0.46, blue: 0.84), Color(red: 0.07, green: 0.26, blue: 0.56)]
        } else {
            colors = [Color(red: 0.22, green: 0.34, blue: 0.50), Color(red: 0.14, green: 0.21, blue: 0.34)]
        }
        return LinearGradient(colors: colors, startPoint: .topLeading, endPoint: .bottomTrailing)
    }
}

struct WatchWeatherRangeBar: View {
    let range: ClosedRange<Double>

    var body: some View {
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.18))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.38, green: 0.82, blue: 1.0), Color(red: 1.0, green: 0.80, blue: 0.28)],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(5, geo.size.width * (range.upperBound - range.lowerBound)))
                    .offset(x: geo.size.width * range.lowerBound)
            }
        }
    }
}

// MARK: - Places, Stats, KeyValue, List, Badges

struct WatchPlacesBlockView: View {
    let surfaceID: String
    let block: WatchSurface.Block
    let onInvokeAction: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(block.places ?? []) { place in
                Button {
                    if let actionID = place.actionId { onInvokeAction(surfaceID, actionID) }
                } label: {
                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 5) {
                            Image(systemName: place.symbol ?? "mappin.circle.fill")
                                .font(.caption2)
                                .foregroundStyle(Color.cantripAccent)
                            Text(place.name)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.primary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                            Spacer(minLength: 2)
                            if let open = place.openNow {
                                Text(open ? "Open" : "Closed")
                                    .font(.system(size: 9, weight: .bold))
                                    .foregroundStyle(open ? .green : .orange)
                            }
                        }
                        let meta = [place.category, place.priceLevel].compactMap { $0 }.joined(separator: " · ")
                        if !meta.isEmpty {
                            Text(meta)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        if let addr = place.address, !addr.isEmpty {
                            Text(addr)
                                .font(.system(size: 10))
                                .foregroundStyle(.tertiary)
                                .lineLimit(2)
                        }
                    }
                    .padding(7)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
            }
        }
    }
}

struct WatchStatBlockView: View {
    let block: WatchSurface.Block

    private var stats: [WatchSurface.StatItem] {
        if let list = block.stats, !list.isEmpty { return list }
        if let label = block.label, let value = block.value {
            return [.init(label: label, value: value, detail: block.detail, symbol: block.symbol, tone: block.tone)]
        }
        return []
    }

    var body: some View {
        let columns = stats.count == 1
            ? [GridItem(.flexible())]
            : [GridItem(.flexible(), spacing: 6), GridItem(.flexible(), spacing: 6)]
        LazyVGrid(columns: columns, alignment: .leading, spacing: 6) {
            ForEach(stats) { stat in
                let tint = WatchSurfaceTone.color(for: stat.tone ?? "accent")
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 4) {
                        if let symbol = stat.symbol, !symbol.isEmpty {
                            Image(systemName: symbol)
                                .font(.system(size: 10, weight: .bold))
                                .foregroundStyle(tint)
                        }
                        Text(stat.label)
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Text(stat.value)
                        .font(.system(size: stats.count == 1 ? 22 : 17, weight: .bold, design: .rounded).monospacedDigit())
                        .foregroundStyle(.primary)
                        .minimumScaleFactor(0.72)
                        .lineLimit(1)
                    if let detail = stat.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
            }
        }
    }
}

struct WatchKeyValueBlockView: View {
    let block: WatchSurface.Block

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let title = block.title, !title.isEmpty {
                Text(title)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            ForEach(block.rows ?? []) { row in
                HStack(alignment: .firstTextBaseline, spacing: 6) {
                    if let symbol = row.symbol, !symbol.isEmpty {
                        Image(systemName: symbol)
                            .font(.system(size: 10))
                            .foregroundStyle(WatchSurfaceTone.color(for: row.tone ?? "neutral"))
                    }
                    Text(row.key)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(row.value)
                        .font(.system(size: 11, weight: .semibold))
                        .foregroundStyle(.primary)
                        .multilineTextAlignment(.trailing)
                        .lineLimit(2)
                        .minimumScaleFactor(0.85)
                }
            }
        }
    }
}

struct WatchListBlockView: View {
    let surfaceID: String
    let block: WatchSurface.Block
    let onInvokeAction: (String, String) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            if let title = block.title, !title.isEmpty {
                Text(title)
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
            }
            ForEach(block.items ?? [], id: \.stableID) { item in
                let rowContent = HStack(alignment: .top, spacing: 6) {
                    if let symbol = item.symbol, !symbol.isEmpty {
                        Image(systemName: symbol)
                            .font(.caption2)
                            .foregroundStyle(WatchSurfaceTone.color(for: item.tone ?? "accent"))
                            .padding(.top, 2)
                    }
                    VStack(alignment: .leading, spacing: 1) {
                        Text(item.title)
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(.primary)
                            .fixedSize(horizontal: false, vertical: true)
                        if let sub = item.subtitle, !sub.isEmpty {
                            Text(sub)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    }
                    Spacer(minLength: 4)
                    if let trailing = item.trailing, !trailing.isEmpty {
                        Text(trailing)
                            .font(.caption2.weight(.bold).monospacedDigit())
                            .foregroundStyle(WatchSurfaceTone.color(for: item.tone ?? "accent"))
                            .lineLimit(1)
                    }
                }
                .padding(7)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 10, style: .continuous))

                if let actionID = item.actionId {
                    Button { onInvokeAction(surfaceID, actionID) } label: { rowContent }
                        .buttonStyle(.plain)
                } else {
                    rowContent
                }
            }
        }
    }
}

struct WatchBadgesBlockView: View {
    let badges: [WatchSurface.Badge]

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 5) {
                ForEach(badges) { badge in
                    let tint = WatchSurfaceTone.color(for: badge.tone ?? "accent")
                    HStack(spacing: 3) {
                        if let symbol = badge.symbol, !symbol.isEmpty {
                            Image(systemName: symbol).font(.system(size: 9))
                        }
                        Text(badge.text)
                            .font(.system(size: 10, weight: .semibold))
                            .lineLimit(1)
                    }
                    .foregroundStyle(tint)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(tint.opacity(0.18), in: Capsule())
                }
            }
        }
    }
}

// MARK: - Progress, Gauge, Timer

struct WatchProgressBlockView: View {
    let block: WatchSurface.Block

    var body: some View {
        let tint = WatchSurfaceTone.color(for: block.tone ?? "accent")
        let fraction = min(1, max(0, block.fraction ?? 0))
        if block.style == "circular" {
            HStack(spacing: 10) {
                Gauge(value: fraction) {
                    Text(block.valueText ?? "\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                } currentValueLabel: {
                    Text(block.valueText ?? "\(Int((fraction * 100).rounded()))%")
                        .font(.system(size: 11, weight: .bold).monospacedDigit())
                }
                .gaugeStyle(.accessoryCircularCapacity)
                .tint(tint)
                .frame(width: 44, height: 44)

                VStack(alignment: .leading, spacing: 2) {
                    if let label = block.label, !label.isEmpty {
                        Text(label)
                            .font(.caption.weight(.semibold))
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    if let detail = block.detail, !detail.isEmpty {
                        Text(detail)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
        } else {
            VStack(alignment: .leading, spacing: 4) {
                HStack {
                    Text(block.label ?? "Progress")
                        .font(.caption2.weight(.semibold))
                        .lineLimit(1)
                    Spacer(minLength: 4)
                    Text(block.valueText ?? "\(Int((fraction * 100).rounded()))%")
                        .font(.caption2.weight(.bold).monospacedDigit())
                        .foregroundStyle(tint)
                }
                ProgressView(value: fraction)
                    .tint(tint)
                if let detail = block.detail, !detail.isEmpty {
                    Text(detail)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
        }
    }
}

struct WatchTimerBlockView: View {
    let block: WatchSurface.Block

    private var targetDate: Date? {
        guard let raw = block.targetDate else { return nil }
        return ISO8601DateFormatter().date(from: raw)
    }

    var body: some View {
        let tint = WatchSurfaceTone.color(for: block.tone ?? "accent")
        HStack(spacing: 8) {
            Image(systemName: block.symbol ?? "timer")
                .font(.body.weight(.semibold))
                .foregroundStyle(tint)
            VStack(alignment: .leading, spacing: 1) {
                Text(block.label ?? "Timer")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                if let targetDate {
                    Text(targetDate, style: .timer)
                        .font(.headline.weight(.bold).monospacedDigit())
                        .foregroundStyle(.primary)
                }
            }
            Spacer(minLength: 4)
        }
        .padding(8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(tint.opacity(0.14), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

// MARK: - Interactive Controls: Toggle, Checklist, Stepper, Actions

struct WatchToggleBlockView: View {
    let surface: WatchSurface
    let block: WatchSurface.Block
    let isBusy: Bool
    let onToggle: (String, String, String, Bool) -> Void

    private var isOn: Bool {
        surface.boolState(for: block.stateKey, fallback: block.isOn ?? false)
    }

    var body: some View {
        let key = block.stateKey ?? block.id ?? "toggle"
        let actionID = block.actionId ?? "toggle-\(key)"
        Toggle(isOn: Binding(
            get: { isOn },
            set: { newValue in
                onToggle(surface.id, actionID, key, newValue)
            }
        )) {
            HStack(spacing: 6) {
                if let symbol = block.symbol, !symbol.isEmpty {
                    Image(systemName: symbol)
                        .font(.caption)
                        .foregroundStyle(isOn ? WatchSurfaceTone.color(for: block.tone ?? "accent") : .secondary)
                }
                VStack(alignment: .leading, spacing: 1) {
                    Text(block.label ?? "Control")
                        .font(.caption.weight(.semibold))
                        .lineLimit(2)
                    if let sub = block.subtitle, !sub.isEmpty {
                        Text(sub)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                }
            }
        }
        .tint(WatchSurfaceTone.color(for: block.tone ?? "accent"))
        .disabled(isBusy)
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct WatchChecklistBlockView: View {
    let surface: WatchSurface
    let block: WatchSurface.Block
    let isBusy: Bool
    let onToggle: (String, String, String, Bool) -> Void

    private var items: [WatchSurface.ChecklistItem] { block.checklistItems ?? [] }

    private var doneCount: Int {
        items.filter { surface.boolState(for: $0.stateKey, fallback: $0.checked) }.count
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text(block.title ?? "Checklist")
                    .font(.caption2.weight(.bold))
                    .foregroundStyle(.secondary)
                Spacer(minLength: 4)
                Text("\(doneCount)/\(items.count)")
                    .font(.system(size: 10, weight: .bold).monospacedDigit())
                    .foregroundStyle(doneCount == items.count && !items.isEmpty ? Color.green : Color.cantripAccent)
            }
            ForEach(items) { item in
                let checked = surface.boolState(for: item.stateKey, fallback: item.checked)
                let actionID = item.actionId ?? item.id
                Button {
                    onToggle(surface.id, actionID, item.stateKey, !checked)
                } label: {
                    HStack(alignment: .top, spacing: 7) {
                        Image(systemName: checked ? "checkmark.circle.fill" : "circle")
                            .font(.footnote)
                            .foregroundStyle(checked ? .green : .secondary)
                            .padding(.top, 1)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(item.label)
                                .font(.caption.weight(.medium))
                                .strikethrough(checked, color: .secondary)
                                .foregroundStyle(checked ? .secondary : .primary)
                                .fixedSize(horizontal: false, vertical: true)
                            if let detail = item.detail, !detail.isEmpty {
                                Text(detail)
                                    .font(.system(size: 10))
                                    .foregroundStyle(.tertiary)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        Spacer(minLength: 2)
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 6)
                    .frame(maxWidth: .infinity, minHeight: 34, alignment: .leading)
                    .background(Color.white.opacity(checked ? 0.04 : 0.08), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
                }
                .buttonStyle(.plain)
                .disabled(isBusy)
            }
        }
    }
}

struct WatchStepperBlockView: View {
    let surface: WatchSurface
    let block: WatchSurface.Block
    let isBusy: Bool
    let onStep: (String, String, String, Double) -> Void

    private var minVal: Double { block.minValue ?? 0 }
    private var maxVal: Double { block.maxValue ?? 100 }
    private var stepVal: Double { max(0.1, block.step ?? 1) }
    private var currentValue: Double {
        surface.numberState(for: block.stateKey, fallback: block.numericValue ?? minVal)
    }

    private var formattedValue: String {
        let text = currentValue.rounded() == currentValue
            ? String(Int(currentValue))
            : String(format: "%.1f", currentValue)
        return text + (block.unit ?? "")
    }

    var body: some View {
        let key = block.stateKey ?? block.id ?? "stepper"
        let actionID = block.actionId ?? "step-\(key)"
        let tint = WatchSurfaceTone.color(for: block.tone ?? "accent")
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 4) {
                if let symbol = block.symbol, !symbol.isEmpty {
                    Image(systemName: symbol)
                        .font(.caption2)
                        .foregroundStyle(tint)
                }
                Text(block.label ?? "Level")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            HStack(spacing: 8) {
                Button {
                    let next = max(minVal, currentValue - stepVal)
                    onStep(surface.id, actionID, key, next)
                } label: {
                    Image(systemName: "minus")
                        .font(.caption.weight(.bold))
                        .frame(width: 34, height: 34)
                        .background(Color.white.opacity(0.14), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy || currentValue <= minVal)
                .accessibilityLabel("Decrease \(block.label ?? "value")")

                Text(formattedValue)
                    .font(.system(size: 18, weight: .bold, design: .rounded).monospacedDigit())
                    .foregroundStyle(.primary)
                    .frame(maxWidth: .infinity)
                    .minimumScaleFactor(0.75)
                    .lineLimit(1)

                Button {
                    let next = min(maxVal, currentValue + stepVal)
                    onStep(surface.id, actionID, key, next)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption.weight(.bold))
                        .frame(width: 34, height: 34)
                        .background(tint.opacity(0.32), in: Circle())
                }
                .buttonStyle(.plain)
                .disabled(isBusy || currentValue >= maxVal)
                .accessibilityLabel("Increase \(block.label ?? "value")")
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.07), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
    }
}

struct WatchActionsBlockView: View {
    let surfaceID: String
    let block: WatchSurface.Block
    let isBusy: Bool
    let onInvokeAction: (String, String) -> Void

    var body: some View {
        VStack(spacing: 6) {
            ForEach(block.buttons ?? []) { button in
                let isDestructive = button.style == "destructive"
                let isProminent = button.style == "prominent"
                if isProminent {
                    Button(role: isDestructive ? .destructive : nil) {
                        onInvokeAction(surfaceID, button.id)
                    } label: {
                        buttonLabel(button)
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(isDestructive ? .red : .cantripAccent)
                    .disabled(isBusy)
                } else {
                    Button(role: isDestructive ? .destructive : nil) {
                        onInvokeAction(surfaceID, button.id)
                    } label: {
                        buttonLabel(button)
                    }
                    .buttonStyle(.bordered)
                    .tint(isDestructive ? .red : .cantripAccent)
                    .disabled(isBusy)
                }
            }
        }
    }

    private func buttonLabel(_ button: WatchSurface.ActionButton) -> some View {
        HStack(spacing: 5) {
            if let symbol = button.symbol, !symbol.isEmpty {
                Image(systemName: symbol).font(.caption)
            }
            Text(button.label)
                .font(.caption.weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .frame(maxWidth: .infinity, minHeight: 34)
    }
}

// MARK: - Helpers

struct WatchStatusPill: View {
    let status: String

    var body: some View {
        let (label, color): (String, Color) = switch status.lowercased() {
        case "approved", "completed": ("Approved", .green)
        case "denied": ("Denied", .red)
        case "submitted": ("Sent", .green)
        case "expired": ("Expired", .orange)
        case "cancelled": ("Closed", .secondary)
        default: (status.capitalized, .secondary)
        }
        Text(label)
            .font(.system(size: 10, weight: .bold))
            .foregroundStyle(color)
            .padding(.horizontal, 7)
            .padding(.vertical, 2)
            .background(color.opacity(0.18), in: Capsule())
    }
}

struct WatchResolvedBanner: View {
    let status: String
    let detail: String?

    var body: some View {
        let (icon, title, color): (String, String, Color) = switch status.lowercased() {
        case "approved": ("checkmark.circle.fill", "Approved", .green)
        case "denied": ("xmark.circle.fill", "Denied", .red)
        case "submitted": ("checkmark.circle.fill", detail ?? "Answered", .green)
        case "expired": ("clock.badge.exclamationmark", "Expired", .orange)
        default: ("minus.circle.fill", detail ?? status.capitalized, .secondary)
        }
        HStack(spacing: 6) {
            Image(systemName: icon)
                .font(.footnote.weight(.bold))
                .foregroundStyle(color)
            Text(title)
                .font(.footnote.weight(.semibold))
                .foregroundStyle(color)
                .lineLimit(2)
            Spacer(minLength: 4)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(color.opacity(0.16), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}

enum WatchSurfaceTone {
    static func color(for tone: String?) -> Color {
        switch tone?.lowercased() {
        case "positive": return .green
        case "warning": return .orange
        case "destructive": return .red
        case "info": return Color(red: 0.36, green: 0.78, blue: 1.0)
        case "neutral": return .secondary
        default: return .cantripAccent
        }
    }
}
