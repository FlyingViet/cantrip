import SwiftUI

/// Visual tokens and layout constants for Cantrip Home's revamped dark interface across macOS and iOS/iPad/Duo.
enum CantripHomeTheme {
    // Deep charcoal surface palette matching the approved Concept 1 & Concept 2 design.
    static let sidebarBackground = Color(red: 0.086, green: 0.090, blue: 0.102)       // #16171A
    static let canvasBackground = Color(red: 0.106, green: 0.110, blue: 0.122)        // #1B1C1F
    static let inspectorBackground = Color(red: 0.090, green: 0.094, blue: 0.110)     // #17181C
    static let composerSurface = Color(red: 0.137, green: 0.145, blue: 0.165)         // #23252A
    static let elevatedSurface = Color(red: 0.149, green: 0.161, blue: 0.192)         // #262931
    static let userBubbleSurface = Color(red: 0.157, green: 0.180, blue: 0.227)       // #282E3A
    static let userBubbleBorder = Color(red: 0.576, green: 0.773, blue: 0.992).opacity(0.22)
    static let cardFill = Color.white.opacity(0.032)
    static let cardBorder = Color.white.opacity(0.075)
    static let hairline = Color.white.opacity(0.07)
    static let activeTileFill = Color.white.opacity(0.09)
    static let activeTileBorder = Color.white.opacity(0.14)
    static let inactiveTileFill = Color.white.opacity(0.028)
    static let inactiveTileBorder = Color.white.opacity(0.05)

    // Accents with WCAG AA contrast on dark charcoal surfaces.
    static let accentBlue = Color(red: 0.231, green: 0.510, blue: 0.965)              // #3B82F6
    static let accentSky = Color(red: 0.376, green: 0.647, blue: 0.980)               // #60A5FA
    static let workingAmber = Color(red: 0.984, green: 0.749, blue: 0.141)            // #FBBF24
    /// Distinct WCAG-AA indigo for passive waiting tabs (#4338CA light / #A5B4FC dark).
    static let waitingIndigo = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.647, green: 0.706, blue: 0.988, alpha: 1)
            : UIColor(red: 0.263, green: 0.220, blue: 0.792, alpha: 1)
    })
    static let waitingBadgeText = Color(UIColor { traits in
        traits.userInterfaceStyle == .dark
            ? UIColor(red: 0.086, green: 0.090, blue: 0.102, alpha: 1)
            : .white
    })
    static let connectedGreen = Color(red: 0.204, green: 0.827, blue: 0.600)          // #34D399
    static let idleDot = Color(red: 0.420, green: 0.443, blue: 0.494)                 // #6B717E
    static let sectionHeaderText = Color(red: 0.569, green: 0.596, blue: 0.659)       // #9198A8 (~6.4:1 on #16171A)
    static let timestampText = Color(red: 0.510, green: 0.537, blue: 0.600)           // #828999 (~5.2:1 on #16171A)

    // Adaptive wide reading column constants (tables/code expand wider than prose).
    static let wideContentMaxWidth: CGFloat = 1020
    static let proseMaxWidth: CGFloat = 820
    static let composerMaxWidth: CGFloat = 960
    static let inspectorIdealWidth: CGFloat = 348
    static let inspectorCompactWidth: CGFloat = 324

    // Appearance-aware helpers: preserve exact Concept 1 charcoal surfaces in Dark Mode while
    // keeping top bar, sidebar, and chat canvas seamless if rendered in Light Mode.
    static func inspectorBackground(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? inspectorBackground : Color(red: 0.945, green: 0.955, blue: 0.972)
    }

    static func elevatedSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? elevatedSurface : Color.white
    }

    static func canvasSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? canvasBackground : Color(red: 0.969, green: 0.973, blue: 0.980)
    }

    static func sidebarSurface(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? sidebarBackground : Color(red: 0.937, green: 0.941, blue: 0.953)
    }

    static func hairline(for colorScheme: ColorScheme) -> Color {
        colorScheme == .dark ? hairline : Color.black.opacity(0.08)
    }

    static func toolbarPillFill(for colorScheme: ColorScheme, active: Bool = false) -> Color {
        if active { return accentSky.opacity(colorScheme == .dark ? 0.16 : 0.14) }
        return colorScheme == .dark ? Color.white.opacity(0.045) : Color.black.opacity(0.045)
    }

    static func toolbarPillBorder(for colorScheme: ColorScheme, active: Bool = false) -> Color {
        if active { return accentSky.opacity(colorScheme == .dark ? 0.34 : 0.42) }
        return colorScheme == .dark ? Color.white.opacity(0.09) : Color.black.opacity(0.10)
    }
}

extension EnvironmentValues {
    /// Constrains prose blocks while letting tables, code fences and rich cards expand to the wider reading column.
    @Entry var cantripProseMaxWidth: CGFloat? = nil
}

// MARK: - Friendly Server Naming & Endpoint Formatting

enum CantripServerDisplay {
    private static let brandCasing: [String: String] = [
        "mac": "Mac",
        "macbook": "MacBook",
        "imac": "iMac",
        "mini": "mini",
        "studio": "Studio",
        "pro": "Pro",
        "air": "Air",
        "mbp": "MBP",
        "mba": "MBA",
        "home": "Home",
        "server": "Server",
    ]

    /// Friendly display name for the sidebar footer and server selector. Preserves explicit custom
    /// names while cleaning raw FQDNs (e.g. `work-mac-mini.cantrip.example` -> `Work Mac mini`).
    static func friendlyName(
        for server: SavedServer?,
        isLocal: Bool = false,
        fallbackHost: String = ""
    ) -> String {
        if let server {
            let trimmed = server.name.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                if isLocal && trimmed == "This Mac" { return trimmed }
                return looksLikeHostname(trimmed) ? humanizeHost(trimmed) : trimmed
            }
            if !server.url.isEmpty, let host = URL(string: server.url)?.host {
                return humanizeHost(host)
            }
            if let direct = server.directAddress, !direct.isEmpty {
                return humanizeHost(direct)
            }
            return "Cantrip"
        }
        let fallback = fallbackHost.trimmingCharacters(in: .whitespacesAndNewlines)
        if fallback.isEmpty || fallback == "Not configured" { return "No Server" }
        return looksLikeHostname(fallback) ? humanizeHost(fallback) : fallback
    }

    /// Full endpoint + transport route shown on hover or inside the server selector popover.
    static func endpointDetail(
        for server: SavedServer?,
        isLocal: Bool,
        activeEndpoint: String,
        routeLabel: String,
        isSelected: Bool
    ) -> String {
        if isLocal {
            return isSelected ? "Cantrip on this Mac · \(routeLabel)" : "Cantrip on this Mac"
        }
        let host: String
        if isSelected, !activeEndpoint.isEmpty, activeEndpoint != "Not configured" {
            host = activeEndpoint
        } else if let server {
            host = URL(string: server.url)?.host ?? (server.url.isEmpty ? (server.directAddress ?? "Local network") : server.url)
        } else {
            host = activeEndpoint
        }
        if isSelected, !routeLabel.isEmpty {
            return "\(host) · \(routeLabel)"
        }
        return host
    }

    static func looksLikeHostname(_ value: String) -> Bool {
        let lower = value.lowercased()
        if lower.contains("://") || lower.hasSuffix(".ts.net") || lower.hasSuffix(".local") {
            return true
        }
        // Single token containing a dot and no spaces (e.g. my-mac.example.com:8443)
        return !value.contains(" ") && value.contains(".")
    }

    static func humanizeHost(_ raw: String) -> String {
        var host = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if let url = URL(string: host), let parsedHost = url.host, !parsedHost.isEmpty {
            host = parsedHost
        }
        // Strip port suffix
        if let colon = host.firstIndex(of: ":"), !host.contains("]") {
            host = String(host[..<colon])
        }
        // Preserve raw IP addresses as-is
        if host.allSatisfy({ $0.isNumber || $0 == "." }) {
            return host
        }
        let lower = host.lowercased()
        if lower == "localhost" { return "This Mac" }
        // Take the leftmost DNS label before `.tail...ts.net`, `.ts.net`, `.local`, or domain suffix
        let label = host.split(separator: ".").first.map(String.init) ?? host
        let tokens = label
            .split(whereSeparator: { $0 == "-" || $0 == "_" })
            .map(String.init)
            .filter { !$0.isEmpty }
        guard !tokens.isEmpty else { return host }
        return tokens.enumerated().map { index, token in
            let key = token.lowercased()
            if let mapped = brandCasing[key] {
                return index == 0 && mapped == "mini" ? "Mini" : mapped
            }
            if token == token.uppercased(), token.count <= 4 { return token }
            return token.prefix(1).uppercased() + token.dropFirst().lowercased()
        }.joined(separator: " ")
    }
}

// MARK: - Concise Real Session Header Metadata

extension CantripRemoteSession {
    /// Human-readable backend label from real session metadata (nil when unknown on older hosts).
    var effectiveBackendLabel: String? {
        if isLocalPrivate == true { return "Private Local" }
        if isMuse == true { return "Muse" }
        guard let backend = backend?.trimmingCharacters(in: .whitespacesAndNewlines),
              !backend.isEmpty else { return nil }
        return backend
    }

    /// Most recent prompt context usage reported in this session's transcript.
    var latestPromptUsage: CantripPromptUsage? {
        transcript.reversed().compactMap(\.promptUsage).first
    }

    /// Concise context usage like `321k / 983k (33%)` or `321k ctx`, from real host data only.
    var conciseContextSummary: String? {
        guard let usage = latestPromptUsage else { return nil }
        guard let tokens = usage.latestContextTokens ?? usage.contextTokens, tokens > 0 else { return nil }
        let used = CantripPromptUsage.compact(tokens)
        if let limit = usage.contextLimit, limit > 0 {
            let maxStr = CantripPromptUsage.compact(limit)
            let pct = CantripPromptUsage.percent(tokens, of: limit)
            return "\(used) / \(maxStr) (\(pct))"
        }
        return "\(used) ctx"
    }

    /// Shorter context pill for narrow headers (e.g. `Copilot · 33% ctx`).
    var compactContextMetadata: String? {
        var parts: [String] = []
        if let backend = effectiveBackendLabel { parts.append(backend) }
        if let usage = latestPromptUsage, let tokens = usage.latestContextTokens ?? usage.contextTokens, tokens > 0 {
            if let limit = usage.contextLimit, limit > 0 {
                parts.append("\(CantripPromptUsage.percent(tokens, of: limit)) ctx")
            } else {
                parts.append("\(CantripPromptUsage.compact(tokens)) ctx")
            }
        }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Full concise header metadata like `Copilot · 321k / 983k (33%)`.
    var conciseHeaderMetadata: String? {
        let parts = [effectiveBackendLabel, conciseContextSummary].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }
}
