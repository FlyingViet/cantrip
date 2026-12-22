import SwiftUI

// Daylight: Familiar's look. A sky that follows the hour, SF Rounded type, frosted cards and
// plain sentences built from real data. Purely visual: every action calls the same store methods.

extension Color {
    init(familiarHex hex: UInt32, opacity: Double = 1) {
        self.init(.sRGB,
                  red: Double((hex >> 16) & 0xFF) / 255,
                  green: Double((hex >> 8) & 0xFF) / 255,
                  blue: Double(hex & 0xFF) / 255,
                  opacity: opacity)
    }
}

/// Daylight colours. Every text colour meets WCAG AA (4.5:1) on every sky stop (FamiliarDaylightTests).
struct FamiliarPalette {
    let ink: Color
    let secondary: Color
    let rule: Color
    let accent: Color
    let calm: Color
    let attention: Color
    let urgent: Color
    let good: Color
    let onAccent: Color

    static func of(_ scheme: ColorScheme) -> FamiliarPalette {
        scheme == .dark
            ? .init(ink: .white, secondary: Color.white.opacity(0.74), rule: Color.white.opacity(0.16),
                    accent: Color(familiarHex: 0xFFC58A), calm: Color(familiarHex: 0x9CC8FF),
                    attention: Color(familiarHex: 0xFFC58A), urgent: Color(familiarHex: 0xFF9A9A),
                    good: Color(familiarHex: 0x9BE7C4), onAccent: Color(familiarHex: 0x2A1A08))
            : .init(ink: Color(familiarHex: 0x16213A), secondary: Color(familiarHex: 0x4A5670),
                    rule: Color(familiarHex: 0x16213A, opacity: 0.10), accent: Color(familiarHex: 0x3343BE),
                    calm: Color(familiarHex: 0x2753AA), attention: Color(familiarHex: 0x874400),
                    urgent: Color(familiarHex: 0x9E231B), good: Color(familiarHex: 0x166339),
                    onAccent: .white)
    }

    func tone(_ tone: FamiliarDashboardTile.Tone) -> Color {
        switch tone {
        case .calm: return calm
        case .attention: return attention
        case .urgent: return urgent
        }
    }
}

enum FamiliarType {
    static func rounded(_ size: CGFloat, _ weight: Font.Weight = .regular) -> Font {
        .system(size: size, weight: weight, design: .rounded)
    }
}

/// The rounded face at a size that follows the reader's text size.
private struct FamiliarScaledFont: ViewModifier {
    @ScaledMetric private var size: CGFloat
    let weight: Font.Weight
    let digits: Bool

    init(size: CGFloat, weight: Font.Weight, digits: Bool) {
        // Display sizes grow more slowly than reading sizes, as the system's own styles do.
        _size = ScaledMetric(wrappedValue: size, relativeTo: size >= 34 ? .largeTitle : .body)
        self.weight = weight
        self.digits = digits
    }

    func body(content: Content) -> some View {
        let font = FamiliarType.rounded(size, weight)
        content.font(digits ? font.monospacedDigit() : font)
    }
}

extension View {
    func familiarFont(_ size: CGFloat, _ weight: Font.Weight = .regular, digits: Bool = false) -> some View {
        modifier(FamiliarScaledFont(size: size, weight: weight, digits: digits))
    }
}

/// The sky behind every screen. Light mode follows the hour (morning, midday, evening, a pale
/// night); dark mode is always the night sky, so the light palette never sits on a dark sky.
struct FamiliarDaylightSky: View {
    @Environment(\.colorScheme) private var scheme

    static func stops(hour: Int, dark: Bool) -> [Color] {
        if dark {
            return [Color(familiarHex: 0x0F1430), Color(familiarHex: 0x231D4A), Color(familiarHex: 0x3A2457)]
        }
        switch hour {
        case 5..<11: return [Color(familiarHex: 0xFFE3CC), Color(familiarHex: 0xF4E6F2), Color(familiarHex: 0xCFE2FF)]
        case 11..<17: return [Color(familiarHex: 0xD3E8FF), Color(familiarHex: 0xE6EEFF), Color(familiarHex: 0xF4F1FF)]
        case 17..<21: return [Color(familiarHex: 0xFFD9C2), Color(familiarHex: 0xE9CFEA), Color(familiarHex: 0xC9D0F4)]
        default: return [Color(familiarHex: 0xE4E2F7), Color(familiarHex: 0xDCDDF5), Color(familiarHex: 0xCBD3F0)]
        }
    }

    var body: some View {
        // Re-reads the hour every 10 minutes; nothing animates in between.
        TimelineView(.periodic(from: .now, by: 600)) { context in
            LinearGradient(colors: Self.stops(hour: Calendar.current.component(.hour, from: context.date), dark: scheme == .dark),
                           startPoint: .top, endPoint: .bottom)
        }
        .ignoresSafeArea()
        .accessibilityHidden(true)
    }
}

/// Words for the day, built from real counts.
enum FamiliarDaySentence {
    static func greeting(now: Date = Date()) -> String {
        switch Calendar.current.component(.hour, from: now) {
        case 5..<12: return "Good morning"
        case 12..<17: return "Good afternoon"
        case 17..<22: return "Good evening"
        default: return "Late night"
        }
    }

    static func waiting(_ count: Int) -> String {
        switch count {
        case 0: return "Nothing needs a yes"
        case 1: return "One thing needs a yes"
        default: return "\(count) things need a yes"
        }
    }
}

extension View {
    /// A frosted Daylight card.
    func familiarGlass(cornerRadius: CGFloat = 26, padding: CGFloat = 16) -> some View {
        self.padding(padding)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            .shadow(color: .black.opacity(0.06), radius: 14, y: 6)
    }
}

/// A round tinted symbol, the icon on every Daylight card.
struct FamiliarGlyph: View {
    let symbol: String
    let tint: Color
    var size: CGFloat = 34

    var body: some View {
        Image(systemName: symbol)
            .font(.system(size: size * 0.44, weight: .semibold))
            .foregroundStyle(tint)
            .frame(width: size, height: size)
            .background(tint.opacity(0.16), in: Circle())
            .accessibilityHidden(true)
    }
}

/// Familiar's presence: a soft gradient orb, not a character. It breathes only while Familiar is
/// working (never with Reduce Motion), so an idle screen draws nothing new.
struct FamiliarPresenceOrb: View {
    var size: CGFloat
    var active: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var breathe = false

    var body: some View {
        Circle()
            .fill(AngularGradient(colors: [Color(familiarHex: 0xFFB38A), Color(familiarHex: 0xB79CFF),
                                           Color(familiarHex: 0x7FC8FF), Color(familiarHex: 0xFFB38A)], center: .center))
            .overlay(Circle().fill(.white.opacity(0.35)).frame(width: size * 0.42).blur(radius: size * 0.12)
                .offset(x: -size * 0.12, y: -size * 0.14))
            .frame(width: size, height: size)
            .scaleEffect(breathe ? 1.06 : 1)
            .animation(breathe ? .easeInOut(duration: 0.9).repeatForever(autoreverses: true) : .default, value: breathe)
            .onChange(of: active && !reduceMotion, initial: true) { _, on in breathe = on }
            .accessibilityHidden(true)
    }
}

/// The row at the top of a Duo pane (and above the companion on iPhone): a round mark, a title and
/// one line under it. Both unfolded panes use it, so their tops line up.
struct FamiliarPaneHeader<Mark: View>: View {
    let title: String
    let subtitle: String
    @ViewBuilder let mark: () -> Mark
    @Environment(\.colorScheme) private var scheme

    static var height: CGFloat { 58 }

    var body: some View {
        let p = FamiliarPalette.of(scheme)
        HStack(spacing: 12) {
            mark().frame(width: 38, height: 38)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(FamiliarType.rounded(17, .semibold)).foregroundStyle(p.ink)
                    .accessibilityAddTraits(.isHeader)
                Text(subtitle).font(FamiliarType.rounded(13)).foregroundStyle(p.secondary).lineLimit(1)
            }
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 16)
        .frame(height: Self.height)
        .overlay(alignment: .bottom) { Rectangle().fill(p.rule).frame(height: 1).padding(.horizontal, 16) }
        .accessibilityElement(children: .combine)
    }
}

/// The mascot name set in Cantrip (synced from the Mac, "Pip" until it arrives), so the companion
/// is "Talk to <name>" everywhere.
private struct FamiliarMascotNameKey: EnvironmentKey {
    static let defaultValue = CantripMascotName.defaultName
}

extension EnvironmentValues {
    var familiarMascotName: String {
        get { self[FamiliarMascotNameKey.self] }
        set { self[FamiliarMascotNameKey.self] = newValue }
    }
}

struct FamiliarMascotNameProvider: ViewModifier {
    @ObservedObject var mascot: CantripHostMascotStore

    func body(content: Content) -> some View {
        content.environment(\.familiarMascotName, CantripMascotName.display(mascot.profile.name))
    }
}
