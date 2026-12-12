import SwiftUI

// MARK: - Illustrated Companion Mascots (Familiar + Specialists + Coding Hub)

enum FamiliarMascotPresence: Equatable, Sendable {
    case speaking
    case active
    case quiet
    case neutral
}

struct FamiliarMascotSpec: Equatable, Identifiable, Sendable {
    var id: String
    var name: String
    var species: String
    var accentHex: String
    var accessory: String

    static let allPresets: [FamiliarMascotSpec] = [
        .init(id: "fox", name: "Luma Fox", species: "fox", accentHex: "#F59E6C", accessory: "sparkle"),
        .init(id: "owl", name: "Sage Owl", species: "owl", accentHex: "#34D399", accessory: "glasses"),
        .init(id: "bear", name: "Nova Bear", species: "bear", accentHex: "#8B5CF6", accessory: "headphones"),
        .init(id: "shiba", name: "Sunny Shiba", species: "shiba", accentHex: "#FB923C", accessory: "sparkle"),
        .init(id: "otter", name: "Sky Otter", species: "otter", accentHex: "#38BDF8", accessory: "compass"),
        .init(id: "cat", name: "Plum Cat", species: "cat", accentHex: "#C084FC", accessory: "leaf"),
        .init(id: "panda", name: "Amber Panda", species: "panda", accentHex: "#FBBF24", accessory: "briefcase"),
        .init(id: "bunny", name: "Mint Bunny", species: "bunny", accentHex: "#2DD4BF", accessory: "heart"),
        .init(id: "bot", name: "Relay Bot", species: "bot", accentHex: "#64748B", accessory: "terminal"),
    ]

    static func resolve(mascotID: String?, agentName: String? = nil, isCoding: Bool = false, accentHex: String? = nil) -> Self {
        if let id = mascotID?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           let found = allPresets.first(where: { $0.id == id || $0.species == id }) {
            return FamiliarMascotSpec(
                id: found.id,
                name: found.name,
                species: found.species,
                accentHex: accentHex ?? found.accentHex,
                accessory: found.accessory
            )
        }
        if isCoding {
            return allPresets.first(where: { $0.id == "bot" })!
        }
        let hay = (agentName ?? "").lowercased()
        let key: String
        if hay.contains("finance") || hay.contains("bill") || hay.contains("budget") { key = "owl" }
        else if hay.contains("travel") || hay.contains("flight") || hay.contains("trip") { key = "otter" }
        else if hay.contains("growth") || hay.contains("market") || hay.contains("promo") { key = "shiba" }
        else if hay.contains("ops") || hay.contains("analytic") || hay.contains("metric") { key = "bear" }
        else if hay.contains("home") || hay.contains("lab") || hay.contains("smart") { key = "cat" }
        else if hay.contains("career") || hay.contains("plan") { key = "panda" }
        else if hay.contains("health") || hay.contains("fit") || hay.contains("well") { key = "bunny" }
        else { key = "fox" }
        let base = allPresets.first(where: { $0.id == key }) ?? allPresets[0]
        return FamiliarMascotSpec(
            id: base.id,
            name: base.name,
            species: base.species,
            accentHex: accentHex ?? base.accentHex,
            accessory: base.accessory
        )
    }
}

struct FamiliarMascotAvatar: View {
    let mascotID: String
    var accentHex: String? = nil
    var size: CGFloat = 38
    var presence: FamiliarMascotPresence = .neutral

    private var spec: FamiliarMascotSpec {
        FamiliarMascotSpec.resolve(mascotID: mascotID, accentHex: accentHex)
    }

    private var tint: Color {
        FamiliarAtmosphereTheme.hexColor(spec.accentHex)
    }

    private var isQuiet: Bool { presence == .quiet }
    private var isSpeaking: Bool { presence == .speaking }

    var body: some View {
        ZStack {
            if isSpeaking {
                Circle()
                    .fill(tint.opacity(0.26))
                    .frame(width: size + 10, height: size + 10)
                    .blur(radius: 4)
            }

            Circle()
                .fill(
                    LinearGradient(
                        colors: [
                            tint.opacity(isQuiet ? 0.20 : 0.42),
                            tint.opacity(isQuiet ? 0.08 : 0.16),
                        ],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: size, height: size)

            mascotFace
                .frame(width: size * 0.74, height: size * 0.74)
                .saturation(isQuiet ? 0.25 : 1.0)
                .opacity(isQuiet ? 0.56 : 1.0)

            Circle()
                .strokeBorder(
                    ringColor,
                    lineWidth: isSpeaking ? 2.4 : (presence == .active ? 1.8 : 1.0)
                )
                .frame(width: size, height: size)
        }
        .frame(width: size + (isSpeaking ? 6 : 0), height: size + (isSpeaking ? 6 : 0))
        .overlay(alignment: .bottomTrailing) {
            if isSpeaking || presence == .active {
                Circle()
                    .fill(isSpeaking ? tint : FamiliarAtmosphereTheme.accentEmerald)
                    .frame(width: max(8, size * 0.24), height: max(8, size * 0.24))
                    .overlay(Circle().strokeBorder(Color(red: 0.06, green: 0.08, blue: 0.15), lineWidth: 1.5))
                    .offset(x: -1, y: -1)
            }
        }
    }

    private var ringColor: Color {
        switch presence {
        case .speaking: return tint
        case .active: return FamiliarAtmosphereTheme.accentEmerald.opacity(0.85)
        case .quiet: return Color.white.opacity(0.14)
        case .neutral: return tint.opacity(0.55)
        }
    }

    @ViewBuilder
    private var mascotFace: some View {
        switch spec.species {
        case "fox", "shiba": foxShibaFace(isShiba: spec.species == "shiba")
        case "owl": owlFace
        case "bear", "panda": bearFace(isPanda: spec.species == "panda")
        case "cat": catFace
        case "otter": otterFace
        case "bunny": bunnyFace
        case "bot": botFace
        default: foxShibaFace(isShiba: false)
        }
    }

    private func foxShibaFace(isShiba: Bool) -> some View {
        let fur = isShiba ? Color(red: 0.96, green: 0.64, blue: 0.31) : Color(red: 0.94, green: 0.52, blue: 0.30)
        let innerEar = Color(red: 0.24, green: 0.15, blue: 0.18)
        let cheek = Color(red: 1.0, green: 0.95, blue: 0.90)
        return ZStack {
            HStack(spacing: size * 0.16) {
                TriangleEar().fill(fur).frame(width: size * 0.22, height: size * 0.24)
                    .overlay(TriangleEar().fill(innerEar).scaleEffect(0.55).offset(y: size * 0.02))
                    .rotationEffect(.degrees(-14))
                TriangleEar().fill(fur).frame(width: size * 0.22, height: size * 0.24)
                    .overlay(TriangleEar().fill(innerEar).scaleEffect(0.55).offset(y: size * 0.02))
                    .rotationEffect(.degrees(14))
            }
            .offset(y: -size * 0.22)
            Circle().fill(fur).frame(width: size * 0.58, height: size * 0.54)
            Ellipse().fill(cheek).frame(width: size * 0.44, height: size * 0.24).offset(y: size * 0.11)
            HStack(spacing: size * 0.16) {
                Circle().fill(Color(red: 0.11, green: 0.12, blue: 0.18)).frame(width: size * 0.085, height: size * 0.085)
                Circle().fill(Color(red: 0.11, green: 0.12, blue: 0.18)).frame(width: size * 0.085, height: size * 0.085)
            }
            .offset(y: -size * 0.01)
            Capsule().fill(Color(red: 0.15, green: 0.12, blue: 0.16))
                .frame(width: size * 0.10, height: size * 0.065)
                .offset(y: size * 0.09)
        }
    }

    private var owlFace: some View {
        let feather = Color(red: 0.26, green: 0.68, blue: 0.56)
        let cream = Color(red: 0.92, green: 0.97, blue: 0.94)
        return ZStack {
            HStack(spacing: size * 0.24) {
                TriangleEar().fill(feather).frame(width: size * 0.16, height: size * 0.18).rotationEffect(.degrees(-20))
                TriangleEar().fill(feather).frame(width: size * 0.16, height: size * 0.18).rotationEffect(.degrees(20))
            }
            .offset(y: -size * 0.22)
            Circle().fill(feather).frame(width: size * 0.58, height: size * 0.56)
            HStack(spacing: size * 0.03) {
                Circle().fill(cream).frame(width: size * 0.22, height: size * 0.22)
                    .overlay(Circle().strokeBorder(Color(red: 0.12, green: 0.24, blue: 0.22), lineWidth: max(1, size * 0.03)))
                    .overlay(Circle().fill(Color(red: 0.10, green: 0.14, blue: 0.20)).frame(width: size * 0.09, height: size * 0.09))
                Circle().fill(cream).frame(width: size * 0.22, height: size * 0.22)
                    .overlay(Circle().strokeBorder(Color(red: 0.12, green: 0.24, blue: 0.22), lineWidth: max(1, size * 0.03)))
                    .overlay(Circle().fill(Color(red: 0.10, green: 0.14, blue: 0.20)).frame(width: size * 0.09, height: size * 0.09))
            }
            .offset(y: -size * 0.02)
            TriangleEar().fill(Color(red: 0.96, green: 0.74, blue: 0.30))
                .frame(width: size * 0.11, height: size * 0.10)
                .rotationEffect(.degrees(180))
                .offset(y: size * 0.10)
        }
    }

    private func bearFace(isPanda: Bool) -> some View {
        let fur = isPanda ? Color(red: 0.96, green: 0.96, blue: 0.98) : Color(red: 0.44, green: 0.35, blue: 0.76)
        let ear = isPanda ? Color(red: 0.16, green: 0.18, blue: 0.24) : Color(red: 0.32, green: 0.24, blue: 0.62)
        let snout = isPanda ? Color.white : Color(red: 0.86, green: 0.82, blue: 0.98)
        return ZStack {
            HStack(spacing: size * 0.26) {
                Circle().fill(ear).frame(width: size * 0.20, height: size * 0.20)
                Circle().fill(ear).frame(width: size * 0.20, height: size * 0.20)
            }
            .offset(y: -size * 0.21)
            Circle().fill(fur).frame(width: size * 0.58, height: size * 0.54)
            if isPanda {
                HStack(spacing: size * 0.12) {
                    Ellipse().fill(ear).frame(width: size * 0.16, height: size * 0.13).rotationEffect(.degrees(-18))
                    Ellipse().fill(ear).frame(width: size * 0.16, height: size * 0.13).rotationEffect(.degrees(18))
                }
                .offset(y: -size * 0.02)
            }
            Ellipse().fill(snout).frame(width: size * 0.28, height: size * 0.20).offset(y: size * 0.10)
            HStack(spacing: size * 0.16) {
                Circle().fill(isPanda ? .white : Color(red: 0.11, green: 0.12, blue: 0.18)).frame(width: size * 0.075, height: size * 0.075)
                Circle().fill(isPanda ? .white : Color(red: 0.11, green: 0.12, blue: 0.18)).frame(width: size * 0.075, height: size * 0.075)
            }
            .offset(y: -size * 0.02)
            Capsule().fill(Color(red: 0.14, green: 0.14, blue: 0.20))
                .frame(width: size * 0.10, height: size * 0.065)
                .offset(y: size * 0.07)
        }
    }

    private var catFace: some View {
        let fur = Color(red: 0.64, green: 0.45, blue: 0.92)
        return ZStack {
            HStack(spacing: size * 0.22) {
                TriangleEar().fill(fur).frame(width: size * 0.18, height: size * 0.22).rotationEffect(.degrees(-12))
                TriangleEar().fill(fur).frame(width: size * 0.18, height: size * 0.22).rotationEffect(.degrees(12))
            }
            .offset(y: -size * 0.22)
            Circle().fill(fur).frame(width: size * 0.56, height: size * 0.52)
            HStack(spacing: size * 0.16) {
                Circle().fill(Color(red: 0.98, green: 0.95, blue: 0.72)).frame(width: size * 0.10, height: size * 0.10)
                Circle().fill(Color(red: 0.98, green: 0.95, blue: 0.72)).frame(width: size * 0.10, height: size * 0.10)
            }
            .offset(y: -size * 0.02)
            TriangleEar().fill(Color(red: 0.96, green: 0.62, blue: 0.76))
                .frame(width: size * 0.09, height: size * 0.07)
                .rotationEffect(.degrees(180))
                .offset(y: size * 0.08)
        }
    }

    private var otterFace: some View {
        let fur = Color(red: 0.30, green: 0.64, blue: 0.88)
        let cream = Color(red: 0.88, green: 0.95, blue: 1.0)
        return ZStack {
            HStack(spacing: size * 0.34) {
                Circle().fill(fur).frame(width: size * 0.15, height: size * 0.15)
                Circle().fill(fur).frame(width: size * 0.15, height: size * 0.15)
            }
            .offset(y: -size * 0.14)
            Ellipse().fill(fur).frame(width: size * 0.58, height: size * 0.50)
            Ellipse().fill(cream).frame(width: size * 0.36, height: size * 0.24).offset(y: size * 0.08)
            HStack(spacing: size * 0.16) {
                Circle().fill(Color(red: 0.08, green: 0.12, blue: 0.20)).frame(width: size * 0.08, height: size * 0.08)
                Circle().fill(Color(red: 0.08, green: 0.12, blue: 0.20)).frame(width: size * 0.08, height: size * 0.08)
            }
            .offset(y: -size * 0.03)
            Ellipse().fill(Color(red: 0.14, green: 0.18, blue: 0.26))
                .frame(width: size * 0.12, height: size * 0.075)
                .offset(y: size * 0.06)
        }
    }

    private var bunnyFace: some View {
        let fur = Color(red: 0.28, green: 0.80, blue: 0.74)
        return ZStack {
            HStack(spacing: size * 0.12) {
                Capsule().fill(fur).frame(width: size * 0.13, height: size * 0.30).rotationEffect(.degrees(-8))
                Capsule().fill(fur).frame(width: size * 0.13, height: size * 0.30).rotationEffect(.degrees(8))
            }
            .offset(y: -size * 0.24)
            Circle().fill(fur).frame(width: size * 0.54, height: size * 0.50).offset(y: size * 0.06)
            HStack(spacing: size * 0.14) {
                Circle().fill(Color(red: 0.09, green: 0.15, blue: 0.18)).frame(width: size * 0.08, height: size * 0.08)
                Circle().fill(Color(red: 0.09, green: 0.15, blue: 0.18)).frame(width: size * 0.08, height: size * 0.08)
            }
            .offset(y: size * 0.04)
            Circle().fill(Color(red: 0.98, green: 0.68, blue: 0.76)).frame(width: size * 0.08, height: size * 0.06).offset(y: size * 0.12)
        }
    }

    private var botFace: some View {
        ZStack {
            RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                .fill(Color(red: 0.24, green: 0.30, blue: 0.44))
                .frame(width: size * 0.58, height: size * 0.48)
                .overlay(
                    RoundedRectangle(cornerRadius: size * 0.16, style: .continuous)
                        .strokeBorder(Color(red: 0.48, green: 0.68, blue: 0.96).opacity(0.6), lineWidth: 1.2)
                )
            HStack(spacing: size * 0.14) {
                Circle().fill(Color(red: 0.45, green: 0.86, blue: 1.0)).frame(width: size * 0.10, height: size * 0.10)
                Circle().fill(Color(red: 0.45, green: 0.86, blue: 1.0)).frame(width: size * 0.10, height: size * 0.10)
            }
            Capsule()
                .fill(Color(red: 0.45, green: 0.86, blue: 1.0).opacity(0.75))
                .frame(width: size * 0.18, height: size * 0.04)
                .offset(y: size * 0.12)
        }
    }
}

private struct TriangleEar: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        p.move(to: CGPoint(x: rect.midX, y: rect.minY))
        p.addLine(to: CGPoint(x: rect.maxX, y: rect.maxY))
        p.addLine(to: CGPoint(x: rect.minX, y: rect.maxY))
        p.closeSubpath()
        return p
    }
}

struct FamiliarMascotPickerSheet: View {
    let agentName: String
    @Binding var selectedMascotID: String
    @Binding var selectedAccentHex: String
    let onSave: () -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 18) {
                    FamiliarMascotAvatar(
                        mascotID: selectedMascotID,
                        accentHex: selectedAccentHex,
                        size: 76,
                        presence: .speaking
                    )
                    .padding(.top, 8)

                    Text("Choose a companion mascot for \(agentName)")
                        .font(.subheadline)
                        .foregroundStyle(FamiliarAtmosphereTheme.secondaryText(colorScheme))

                    LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 112), spacing: 12)], spacing: 12) {
                        ForEach(FamiliarMascotSpec.allPresets) { preset in
                            let selected = selectedMascotID == preset.id
                            Button {
                                selectedMascotID = preset.id
                                selectedAccentHex = preset.accentHex
                            } label: {
                                VStack(spacing: 6) {
                                    FamiliarMascotAvatar(
                                        mascotID: preset.id,
                                        accentHex: preset.accentHex,
                                        size: 46,
                                        presence: selected ? .speaking : .neutral
                                    )
                                    Text(preset.name)
                                        .font(.caption.weight(.semibold))
                                        .foregroundStyle(FamiliarAtmosphereTheme.primaryText(colorScheme))
                                        .lineLimit(1)
                                }
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 10)
                                .familiarGlassCard(cornerRadius: 14, elevated: selected)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 14, style: .continuous)
                                        .strokeBorder(selected ? FamiliarAtmosphereTheme.violet(colorScheme) : .clear, lineWidth: 1.5)
                                )
                            }
                            .buttonStyle(.plain)
                        }
                    }

                    HStack(spacing: 10) {
                        ForEach(CantripAgentStyle.accentChoices, id: \.hex) { choice in
                            Button {
                                selectedAccentHex = choice.hex
                            } label: {
                                Circle()
                                    .fill(FamiliarAtmosphereTheme.hexColor(choice.hex))
                                    .frame(width: 28, height: 28)
                                    .overlay(
                                        Circle().strokeBorder(.white, lineWidth: selectedAccentHex.caseInsensitiveCompare(choice.hex) == .orderedSame ? 2.5 : 0)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.top, 4)
                }
                .padding(16)
            }
            .background(FamiliarAtmosphereBackdrop(domain: .team))
            .navigationTitle("Mascot Companion")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Cancel") { dismiss() }
                }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        onSave()
                        dismiss()
                    }
                }
            }
        }
    }
}
