import Foundation
import ImageIO

extension BrowserPreview {
    /// Maximum number of console/network diagnostics kept in memory per tab.
    static let maxDiagnostics = 30
    /// Maximum character length of a returned element's `outerHTML` snippet.
    static let maxOuterHTMLLength = 1200
    /// Maximum character length of a diagnostic entry message.
    static let maxDiagnosticMessageLength = 500
    /// Maximum character length of a scrubbed URL/source string.
    static let maxScrubbedURLLength = 300
    /// Maximum width of a cropped element JPEG returned by `/api/v1/browser/pick`.
    static let maxCropWidth = 640
    /// Pixel padding added around the element's bounding box when cropping.
    static let cropPaddingPixels = 16

    struct ElementRect: Codable, Equatable, Sendable {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
    }

    struct PickRequest: Decodable, Equatable {
        let x: Double
        let y: Double
        var onDemand: Bool? = nil
    }

    struct PickedElement: Codable, Equatable, Sendable {
        let url: String
        let title: String
        let viewportWidth: Int
        let viewportHeight: Int
        let selector: String
        let tagName: String
        let testID: String?
        let componentHint: String?
        let role: String?
        let accessibleName: String?
        let outerHTML: String
        let outerHTMLTruncated: Bool
        /// Border box in viewport-relative CSS pixels.
        let rect: ElementRect
        /// Border box normalized to `[0, 1]` relative to the rendered frame viewport.
        let normalizedRect: ElementRect
        /// Curated key computed layout & visual styles.
        let computedStyles: [String: String]
        /// Padded cropped element JPEG (base64 in JSON); nil if the element is offscreen/empty.
        let cropJPEG: Data?
        let cropWidth: Int?
        let cropHeight: Int?
        let capturedAt: String
    }

    struct DiagnosticEntry: Codable, Equatable, Identifiable, Sendable {
        let id: String
        /// `"console"`, `"exception"`, or `"network"`.
        let kind: String
        /// `"error"` or `"warning"`.
        let level: String
        let message: String
        /// Scrubbed file:line or scrubbed request URL.
        let source: String?
        let method: String?
        let statusCode: Int?
        let timestamp: String
    }

    struct DiagnosticsSnapshot: Codable, Equatable, Sendable {
        let url: String
        let title: String
        let active: Bool
        let entries: [DiagnosticEntry]
        let totalCaptured: Int
    }

    /// Viewport & scroll geometry used to map normalized screenshot taps to CDP document
    /// coordinates and map CDP border quads back into normalized overlay/crop boxes.
    struct ViewportMetrics: Equatable, Sendable {
        /// Screenshot viewport DIP dimensions (`deviceWidth` × `deviceHeight`, including scrollbars).
        let frameWidth: Double
        let frameHeight: Double
        /// Visual viewport scroll offset in CSS pixels (`cssVisualViewport.pageX` / `pageY`).
        let scrollX: Double
        let scrollY: Double
        /// Visual viewport pinch-zoom scale (usually `1.0`).
        let scale: Double
        /// Browser page zoom factor (`cssVisualViewport.zoom`, e.g. `1.5` at 150% zoom).
        let zoom: Double

        init(
            frameWidth: Double,
            frameHeight: Double,
            scrollX: Double = 0,
            scrollY: Double = 0,
            scale: Double = 1,
            zoom: Double = 1
        ) {
            self.frameWidth = frameWidth
            self.frameHeight = frameHeight
            self.scrollX = scrollX
            self.scrollY = scrollY
            self.scale = scale > 0 && scale.isFinite ? scale : 1
            self.zoom = zoom > 0 && zoom.isFinite ? zoom : 1
        }

        private var effectiveScale: Double { scale * zoom }

        /// Maps normalized `(x, y)` in `[0, 1]` on the rendered screenshot to document-relative CSS
        /// integer coordinates expected by CDP `DOM.getNodeForLocation`.
        func documentPoint(normalizedX: Double, normalizedY: Double) -> (x: Int, y: Int)? {
            guard normalizedX.isFinite, normalizedY.isFinite,
                  (0.0...1.0).contains(normalizedX), (0.0...1.0).contains(normalizedY),
                  frameWidth > 0, frameHeight > 0, frameWidth.isFinite, frameHeight.isFinite else {
                return nil
            }
            let docX = scrollX + (normalizedX * frameWidth) / effectiveScale
            let docY = scrollY + (normalizedY * frameHeight) / effectiveScale
            return (max(0, Int(docX.rounded())), max(0, Int(docY.rounded())))
        }

        /// Converts an 8-element CDP box-model quad (`[x1,y1, x2,y2, x3,y3, x4,y4]`) into an
        /// axis-aligned viewport-relative CSS bounding box.
        static func rect(fromQuad quad: [Double]) -> ElementRect? {
            guard quad.count == 8, quad.allSatisfy(\.isFinite) else { return nil }
            let xs = [quad[0], quad[2], quad[4], quad[6]]
            let ys = [quad[1], quad[3], quad[5], quad[7]]
            guard let minX = xs.min(), let maxX = xs.max(),
                  let minY = ys.min(), let maxY = ys.max() else { return nil }
            return BrowserPreview.sanitizedElementRect(
                ElementRect(x: minX, y: minY, width: max(0, maxX - minX), height: max(0, maxY - minY))
            )
        }

        /// Normalizes a viewport-relative CSS bounding box into `[0, 1]` coordinates matching the
        /// rendered screenshot frame, clamped to visible bounds.
        func normalizedRect(for rect: ElementRect) -> ElementRect {
            guard frameWidth > 0, frameHeight > 0 else {
                return ElementRect(x: 0, y: 0, width: 0, height: 0)
            }
            let x0 = min(max((rect.x * effectiveScale) / frameWidth, 0), 1)
            let y0 = min(max((rect.y * effectiveScale) / frameHeight, 0), 1)
            let x1 = min(max(((rect.x + rect.width) * effectiveScale) / frameWidth, 0), 1)
            let y1 = min(max(((rect.y + rect.height) * effectiveScale) / frameHeight, 0), 1)
            return ElementRect(x: x0, y: y0, width: max(0, x1 - x0), height: max(0, y1 - y0))
        }
    }

    /// Clamps element geometry to sane finite bounds so untrusted page values can never overflow `Int`.
    static func sanitizedElementRect(_ rect: ElementRect) -> ElementRect {
        func clampCoord(_ v: Double) -> Double {
            guard v.isFinite else { return 0 }
            return min(max(v, -100_000), 100_000)
        }
        func clampSize(_ v: Double) -> Double {
            guard v.isFinite else { return 0 }
            return min(max(v, 0), 100_000)
        }
        return ElementRect(
            x: clampCoord(rect.x),
            y: clampCoord(rect.y),
            width: clampSize(rect.width),
            height: clampSize(rect.height)
        )
    }

    /// Validates an HTML/SVG tag name against strict identifier characters to block prompt/markup injection.
    static func sanitizeTagName(_ raw: String) -> String {
        let lower = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard lower.range(of: #"^[a-z][a-z0-9:-]{0,63}$"#, options: .regularExpression) != nil else {
            return "element"
        }
        return lower
    }

    // MARK: - In-Memory Diagnostics Ring Buffer

    /// Strictly in-memory ring buffer for scrubbed console & network error diagnostics.
    /// Never written to disk or transcripts unless explicitly attached to a prompt by the user.
    struct DiagnosticsRingBuffer: Equatable, Sendable {
        let capacity: Int
        private(set) var targetID: String?
        private(set) var entries: [DiagnosticEntry] = []
        private(set) var totalCaptured: Int = 0

        init(capacity: Int = BrowserPreview.maxDiagnostics) {
            self.capacity = max(1, capacity)
        }

        mutating func append(_ entry: DiagnosticEntry, forTarget targetID: String) {
            if self.targetID != targetID {
                self.targetID = targetID
                entries.removeAll(keepingCapacity: true)
                totalCaptured = 0
            }
            entries.append(entry)
            totalCaptured += 1
            if entries.count > capacity {
                entries.removeFirst(entries.count - capacity)
            }
        }

        mutating func resetIfTargetChanged(_ targetID: String) {
            guard self.targetID != targetID else { return }
            self.targetID = targetID
            entries.removeAll(keepingCapacity: true)
            totalCaptured = 0
        }

        mutating func clear() {
            targetID = nil
            entries.removeAll(keepingCapacity: false)
            totalCaptured = 0
        }

        func snapshot(url: String, title: String, active: Bool, forTarget targetID: String) -> DiagnosticsSnapshot {
            let matching = self.targetID == targetID
            return DiagnosticsSnapshot(
                url: BrowserPreview.scrubURL(url),
                title: title,
                active: active,
                entries: matching ? entries : [],
                totalCaptured: matching ? totalCaptured : 0
            )
        }
    }

    // MARK: - Privacy & Secret Scrubbing

    private static let safeDiagnosticHeaderAllowlist: Set<String> = [
        "content-type", "cache-control", "x-request-id", "retry-after", "content-length", "location",
    ]

    private static let sensitiveHeaderSubstrings = [
        "auth", "cookie", "token", "secret", "key", "session", "credential", "password", "passwd",
        "signature", "jwt", "bearer", "csrf", "xsrf", "private",
    ]

    private static let sensitiveQuerySubstrings = [
        "token", "key", "secret", "auth", "password", "passwd", "pwd", "session", "sid",
        "cookie", "jwt", "sig", "signature", "credential", "code", "bearer", "private", "oauth", "nonce",
        "state", "api_key", "apikey", "access_token", "refresh_token", "id_token", "client_secret",
        "x-amz-signature", "x-goog-signature",
    ]

    private static let privateHostPatterns = [
        "vault.bitwarden.com", "vault.bitwarden.eu", "passwords.google.com",
        "1password.com", "1password.eu", "1password.ca",
        "lastpass.com", "vault.dashlane.com", "app.dashlane.com",
        "pass.proton.me",
    ]

    /// Strips BOM, C0 control characters, and embedded tabs/newlines (matching WHATWG URL preprocessing).
    static func normalizeURLForPrivacyCheck(_ raw: String) -> String {
        let filtered = raw.unicodeScalars.filter { scalar in
            let v = scalar.value
            if v == 0xFEFF || v == 0x7F || v <= 0x1F { return false }
            return true
        }
        return String(String.UnicodeScalarView(filtered)).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// True when a web host belongs to a password-manager vault that must never be captured.
    static func isPrivatePasswordManagerURL(_ raw: String) -> Bool {
        let normalized = normalizeURLForPrivacyCheck(raw)
        guard let components = URLComponents(string: normalized),
              var host = components.host?.lowercased(), !host.isEmpty else { return false }
        while host.hasSuffix(".") { host.removeLast() }
        guard !host.isEmpty else { return false }
        for blocked in privateHostPatterns {
            if host == blocked || host.hasSuffix("." + blocked) { return true }
        }
        if host == "icloud.com" || host.hasSuffix(".icloud.com")
            || host == "icloud.com.cn" || host.hasSuffix(".icloud.com.cn") {
            var segments: [String] = []
            for rawPart in components.path.split(separator: "/") {
                let part = rawPart.lowercased()
                if part.isEmpty || part == "." { continue }
                if part == ".." {
                    if !segments.isEmpty { segments.removeLast() }
                } else {
                    segments.append(part)
                }
            }
            if segments.first == "passwords" {
                return true
            }
        }
        return false
    }

    static func isSensitiveHeaderName(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return sensitiveHeaderSubstrings.contains { lower.contains($0) }
    }

    /// Keeps only safe diagnostic headers and strips Authorization/Cookie/token/key headers unconditionally.
    static func scrubHeaders(_ headers: [String: String]) -> [String: String] {
        var result: [String: String] = [:]
        for (key, value) in headers {
            let lower = key.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            guard safeDiagnosticHeaderAllowlist.contains(lower), !isSensitiveHeaderName(lower) else { continue }
            result[lower] = lower == "location" ? scrubURL(value) : scrubText(value, maxLength: 160)
        }
        return result
    }

    static func isSensitiveQueryParam(_ name: String) -> Bool {
        let lower = name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if lower == "sig" || lower == "sid" || lower == "pwd" || lower == "code" || lower == "key" || lower == "auth" || lower == "state" {
            return true
        }
        return sensitiveQuerySubstrings.contains { token in
            // Avoid redacting benign words like "code" inside "zipcode" or "key" inside "monkey" unless bounded.
            switch token {
            case "code", "sig", "sid", "pwd", "key", "state":
                let parts = lower.split { !$0.isLetter && !$0.isNumber }
                return parts.contains(Substring(token)) || (lower.hasSuffix(token) && (lower.hasPrefix("api") || lower.hasPrefix("x-")))
            default:
                return lower.contains(token)
            }
        }
    }

    /// Strips userinfo, sensitive query params (including nested redirect URLs), OAuth fragments, and private URLs.
    static func scrubURL(_ raw: String, maxLength: Int = maxScrubbedURLLength, depth: Int = 0) -> String {
        let trimmed = normalizeURLForPrivacyCheck(raw)
        guard !trimmed.isEmpty else { return "" }
        if isPrivate(url: trimmed) { return "[private-page]" }

        var cleaned = trimmed
        if var components = URLComponents(string: trimmed) {
            components.user = nil
            components.password = nil
            if let items = components.queryItems, !items.isEmpty {
                components.queryItems = items.map { item in
                    let val = item.value ?? ""
                    if isSensitiveQueryParam(item.name) || looksLikeSecretToken(val) {
                        return URLQueryItem(name: item.name, value: "[redacted]")
                    }
                    if depth < 2 {
                        let decodedVal = val.removingPercentEncoding ?? val
                        let lowerVal = decodedVal.lowercased()
                        if lowerVal.hasPrefix("http://") || lowerVal.hasPrefix("https://")
                            || lowerVal.hasPrefix("ws://") || lowerVal.hasPrefix("wss://") {
                            return URLQueryItem(name: item.name, value: scrubURL(decodedVal, maxLength: maxLength, depth: depth + 1))
                        }
                        if decodedVal.contains("?") || decodedVal.contains("&") {
                            return URLQueryItem(name: item.name, value: scrubInlineQueryParams(in: decodedVal))
                        }
                    }
                    return item
                }
            }
            if let fragment = components.fragment,
               fragment.contains("=") || looksLikeSecretToken(fragment) {
                components.fragment = nil
            }
            if let rebuilt = components.string {
                cleaned = rebuilt
            }
        } else {
            cleaned = scrubInlineQueryParams(in: cleaned)
        }
        cleaned = cleaned.replacingOccurrences(of: "%5Bredacted%5D", with: "[redacted]")
        return truncate(cleaned, maxLength: maxLength)
    }

    private static func looksLikeSecretToken(_ value: String) -> Bool {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.count >= 12 else { return false }
        if trimmed.hasPrefix("eyJ") && trimmed.split(separator: ".").count == 3 { return true }
        let prefixes = [
            "ghp_", "gho_", "ghu_", "ghs_", "ghr_", "github_pat_",
            "sk-", "sk_live_", "sk_test_",
            "xoxb-", "xoxp-", "xoxa-", "xoxe-", "xoxr-", "xoxs-",
            "AIza", "AKIA",
        ]
        return prefixes.contains { trimmed.hasPrefix($0) }
    }

    private static let authHeaderRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:proxy-)?authorization\s*[:=]\s*[^\r\n,;\"']+"#
    )
    private static let cookieHeaderRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:set-)?cookie\s*[:=]\s*[^\r\n\"']+"#
    )
    private static let jsonSecretKeyValueRegex = try! NSRegularExpression(
        pattern: #"(?i)([\"'](?:(?:proxy-)?authorization|(?:set-)?cookie|x-api-key|x-auth-token|x-csrf-token|x-session-token|cf-access-client-secret|access_token|refresh_token|id_token|api_?key|client_secret|password|passwd|pwd|session_?id|auth_?token|token|secret)[\"']\s*:\s*[\"'])[^\"'\r\n]+([\"'])"#
    )
    private static let bearerTokenRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(bearer|basic|token)\s+[A-Za-z0-9._~+/=-]{8,}"#
    )
    private static let jwtRegex = try! NSRegularExpression(
        pattern: #"\beyJ[A-Za-z0-9_-]{8,}\.eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{6,}\b"#
    )
    private static let knownSecretRegex = try! NSRegularExpression(
        pattern: #"\b(?:gh[pousr]_[A-Za-z0-9_]{10,}|github_pat_[A-Za-z0-9_]{12,}|sk-(?:proj-|live-|test-)?[A-Za-z0-9_-]{14,}|sk_(?:live|test)_[A-Za-z0-9]{14,}|xox[baprse]-[A-Za-z0-9-]{10,}|AIza[0-9A-Za-z_-]{18,}|AKIA[0-9A-Z]{16})\b"#
    )
    private static let inlineURLRegex = try! NSRegularExpression(
        pattern: #"(?i)\b(?:https?|wss?|file|chrome-extension|moz-extension)://[^\s\"'<>)\]]+"#
    )
    private static let inlineQuerySecretRegex = try! NSRegularExpression(
        pattern: #"(?i)((?:[?&]|&amp;)(?:access_token|refresh_token|id_token|api_?key|client_secret|password|passwd|pwd|session_?id|sid|auth_?token|auth|token|secret|signature|sig|code|key|state|x-amz-signature|x-amz-security-token|x-goog-signature)=)[^&#\s\"'<>]+"#
    )
    private static let bareKeySecretRegex = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:access_token|refresh_token|id_token|api_?key|client_secret|password|passwd|pwd|session_?id|auth_?token|token|secret|x-api-key)\s*[:=]\s*)[^\s&;,\"'<>}\]]+"#
    )

    private static func scrubInlineQueryParams(in text: String) -> String {
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return inlineQuerySecretRegex.stringByReplacingMatches(in: text, range: range, withTemplate: "$1[redacted]")
    }

    /// Scrubs auth headers, cookies, JSON secret pairs, bearer/JWT/provider tokens, and query secrets from free text.
    static func scrubText(_ raw: String, maxLength: Int = maxDiagnosticMessageLength) -> String {
        var text = raw.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
        // Scrub embedded URLs (http/https/ws/wss/file/extension) first so userinfo & query secrets are normalized.
        let urlMatches = inlineURLRegex.matches(in: text, range: NSRange(text.startIndex..<text.endIndex, in: text))
        for match in urlMatches.reversed() {
            guard let swiftRange = Range(match.range, in: text) else { continue }
            let original = String(text[swiftRange])
            let scrubbed = scrubURL(original, maxLength: maxScrubbedURLLength)
            text.replaceSubrange(swiftRange, with: scrubbed)
        }
        text = jsonSecretKeyValueRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "$1[redacted]$2"
        )
        text = scrubInlineQueryParams(in: text)
        text = bareKeySecretRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "$1[redacted]"
        )
        text = authHeaderRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "Authorization: [redacted]"
        )
        text = cookieHeaderRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "Cookie: [redacted]"
        )
        text = bearerTokenRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "$1 [redacted]"
        )
        text = jwtRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "[redacted-jwt]"
        )
        text = knownSecretRegex.stringByReplacingMatches(
            in: text, range: NSRange(text.startIndex..<text.endIndex, in: text),
            withTemplate: "[redacted]"
        )
        let collapsed = text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
        return truncate(collapsed, maxLength: maxLength)
    }

    /// Quote-aware `<input ...>` matcher so `>` inside quoted attribute values cannot truncate tag bounds.
    private static let sensitiveInputTagRegex = try! NSRegularExpression(
        pattern: #"(?i)<input\b(?:\"[^\"]*\"|'[^']*'|[^>])*>"#
    )
    private static let sensitiveInputTypeRegex = try! NSRegularExpression(
        pattern: #"(?i)\btype\s*=\s*[\"']?(?:password|hidden)\b"#
    )
    private static let inputValueAttrRegex = try! NSRegularExpression(
        pattern: #"(?i)(\bvalue\s*=\s*)(?:\"[^\"]*\"|'[^']*'|[^\s>]+)"#
    )
    private static let sensitiveTextareaRegex = try! NSRegularExpression(
        pattern: #"(?is)(<textarea\b(?:\"[^\"]*\"|'[^']*'|[^>])*>)([\s\S]*?)(</textarea>)"#
    )
    private static let sensitiveMetaTagRegex = try! NSRegularExpression(
        pattern: #"(?i)<meta\b(?:\"[^\"]*\"|'[^']*'|[^>])*>"#
    )
    private static let metaContentAttrRegex = try! NSRegularExpression(
        pattern: #"(?i)(\bcontent\s*=\s*)(?:\"[^\"]*\"|'[^']*'|[^\s>]+)"#
    )
    private static let sensitiveHTMLAttrRegex = try! NSRegularExpression(
        pattern: #"(?i)(\b(?:data-(?:[a-z0-9_-]*(?:token|secret|key|auth|csrf|session|password|passwd|credential)[a-z0-9_-]*)|authorization|cookie|x-api-key)\s*=\s*)(?:\"[^\"]*\"|'[^']*'|[^\s>]+)"#
    )
    private static let sensitiveFieldKeywords = [
        "password", "passwd", "passcode", "secret", "token", "csrf", "apikey", "api_key",
        "ssn", "cvv", "cvc", "credit", "cc-number", "cc-csc", "cc-exp", "one-time-code",
        "otp", "pin", "recovery", "mnemonic",
    ]

    /// Redacts password/hidden/OTP/payment input values, sensitive textareas & CSRF meta tags,
    /// secret data attributes, and inline tokens from element `outerHTML`, then truncates cleanly.
    static func sanitizeOuterHTML(_ raw: String, maxLength: Int = maxOuterHTMLLength) -> (html: String, truncated: Bool) {
        var html = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !html.isEmpty else { return ("", false) }

        // Redact `value` on password/hidden/sensitive `<input>` tags (quote-aware).
        let inputMatches = sensitiveInputTagRegex.matches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html))
        for match in inputMatches.reversed() {
            guard let swiftRange = Range(match.range, in: html) else { continue }
            let tag = String(html[swiftRange])
            let lower = tag.lowercased()
            let isPasswordOrHidden = sensitiveInputTypeRegex.firstMatch(
                in: tag, range: NSRange(tag.startIndex..<tag.endIndex, in: tag)
            ) != nil
            let sensitiveInput = isPasswordOrHidden || sensitiveFieldKeywords.contains { lower.contains($0) }
            if sensitiveInput {
                let redactedTag = inputValueAttrRegex.stringByReplacingMatches(
                    in: tag, range: NSRange(tag.startIndex..<tag.endIndex, in: tag),
                    withTemplate: #"$1"[redacted]""#
                )
                html.replaceSubrange(swiftRange, with: redactedTag)
            }
        }

        // Redact body content inside sensitive `<textarea>` elements.
        let textareaMatches = sensitiveTextareaRegex.matches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html))
        for match in textareaMatches.reversed() {
            guard match.numberOfRanges >= 4,
                  let openRange = Range(match.range(at: 1), in: html),
                  let bodyRange = Range(match.range(at: 2), in: html) else { continue }
            let openLower = html[openRange].lowercased()
            if sensitiveFieldKeywords.contains(where: { openLower.contains($0) }) {
                html.replaceSubrange(bodyRange, with: "[redacted]")
            }
        }

        // Redact `content` on `<meta>` tags carrying CSRF/auth tokens.
        let metaMatches = sensitiveMetaTagRegex.matches(in: html, range: NSRange(html.startIndex..<html.endIndex, in: html))
        for match in metaMatches.reversed() {
            guard let swiftRange = Range(match.range, in: html) else { continue }
            let tag = String(html[swiftRange])
            let lower = tag.lowercased()
            if ["csrf", "token", "secret", "api-key", "api_key", "apikey", "auth", "nonce"].contains(where: { lower.contains($0) }) {
                let redacted = metaContentAttrRegex.stringByReplacingMatches(
                    in: tag, range: NSRange(tag.startIndex..<tag.endIndex, in: tag),
                    withTemplate: #"$1"[redacted]""#
                )
                html.replaceSubrange(swiftRange, with: redacted)
            }
        }

        // Redact sensitive attribute values anywhere in the snippet.
        html = sensitiveHTMLAttrRegex.stringByReplacingMatches(
            in: html, range: NSRange(html.startIndex..<html.endIndex, in: html),
            withTemplate: #"$1"[redacted]""#
        )

        let scrubbed = scrubText(html, maxLength: maxLength + 1)
        if scrubbed.count > maxLength {
            return (truncate(scrubbed, maxLength: maxLength), true)
        }
        return (scrubbed, scrubbed.count < raw.trimmingCharacters(in: .whitespacesAndNewlines).count && scrubbed.hasSuffix("…"))
    }

    static func truncate(_ text: String, maxLength: Int) -> String {
        guard maxLength > 1, text.count > maxLength else { return text }
        return String(text.prefix(maxLength - 1)) + "…"
    }

    // MARK: - Computed Styles & Selector Helpers

    private static let keyComputedStyleNames: [String] = [
        "display", "position", "width", "height", "box-sizing",
        "margin", "padding",
        "flex-direction", "justify-content", "align-items", "gap", "grid-template-columns",
        "font-family", "font-size", "font-weight", "line-height",
        "color", "background-color", "border-radius", "opacity", "z-index", "overflow", "visibility",
    ]

    private static let alwaysKeepStyleNames: Set<String> = [
        "display", "position", "width", "height", "color", "font-size",
    ]

    private static let noisyDefaultStyleValues: Set<String> = [
        "", "auto", "normal", "none", "0px", "0px 0px", "0px 0px 0px 0px", "visible", "static",
        "1", "rgba(0, 0, 0, 0)", "transparent", "content-box", "row",
    ]

    /// Extracts a concise dictionary of key layout & typography styles from CDP `CSS.getComputedStyleForNode`.
    static func extractComputedStyles(from rawList: [[String: Any]]) -> [String: String] {
        var lookup: [String: String] = [:]
        for item in rawList {
            guard let name = item["name"] as? String, let value = item["value"] as? String else { continue }
            lookup[name] = value
        }
        var result: [String: String] = [:]
        for key in keyComputedStyleNames {
            guard let rawValue = lookup[key] else { continue }
            let value = rawValue.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !value.isEmpty else { continue }
            if !alwaysKeepStyleNames.contains(key), noisyDefaultStyleValues.contains(value) {
                continue
            }
            if key == "overflow", value == "visible" { continue }
            result[key] = scrubText(value, maxLength: 120)
        }
        return result
    }

    /// Converts CDP's alternating `["attr", "value", ...]` attribute array into a dictionary.
    static func parseCDPAttributes(_ raw: [String]) -> [String: String] {
        var result: [String: String] = [:]
        var i = 0
        while i + 1 < raw.count {
            result[raw[i].lowercased()] = raw[i + 1]
            i += 2
        }
        return result
    }

    /// Builds a best-effort CSS selector from a single node's tag & attributes when JS ancestor lookup is unavailable.
    static func fallbackSelector(tagName: String, attributes: [String: String]) -> String {
        let tag = tagName.lowercased().isEmpty ? "div" : tagName.lowercased()
        if let id = attributes["id"]?.trimmingCharacters(in: .whitespacesAndNewlines), !id.isEmpty,
           id.range(of: #"^[A-Za-z_-][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil {
            return "#\(id)"
        }
        for testAttr in ["data-testid", "data-test", "data-cy"] {
            if let val = attributes[testAttr]?.trimmingCharacters(in: .whitespacesAndNewlines), !val.isEmpty {
                let escaped = val.replacingOccurrences(of: "\"", with: "\\\"")
                return "\(tag)[\(testAttr)=\"\(escaped)\"]"
            }
        }
        if let cls = attributes["class"] {
            let classes = cls.split(whereSeparator: \.isWhitespace)
                .map(String.init)
                .filter { $0.range(of: #"^[A-Za-z_-][A-Za-z0-9_-]*$"#, options: .regularExpression) != nil }
                .prefix(2)
            if !classes.isEmpty {
                return tag + "." + classes.joined(separator: ".")
            }
        }
        return tag
    }

    // MARK: - Element JPEG Cropping

    /// Crops a full-frame JPEG around `normalizedRect` (with visual padding) and scales to at most `maxWidth`.
    static func cropJPEG(
        _ data: Data,
        normalizedRect: ElementRect,
        padding: Int = cropPaddingPixels,
        maxWidth: Int = maxCropWidth,
        quality: Double = 0.78
    ) -> (data: Data, width: Int, height: Int)? {
        guard normalizedRect.width > 0, normalizedRect.height > 0,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let fullImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else { return nil }
        let imgW = Double(fullImage.width)
        let imgH = Double(fullImage.height)
        guard imgW > 0, imgH > 0 else { return nil }

        let pad = Double(max(0, padding))
        let x0 = max(0, floor(normalizedRect.x * imgW - pad))
        let y0 = max(0, floor(normalizedRect.y * imgH - pad))
        let x1 = min(imgW, ceil((normalizedRect.x + normalizedRect.width) * imgW + pad))
        let y1 = min(imgH, ceil((normalizedRect.y + normalizedRect.height) * imgH + pad))
        let cropW = x1 - x0
        let cropH = y1 - y0
        guard cropW >= 4, cropH >= 4 else { return nil }

        guard let cropped = fullImage.cropping(to: CGRect(x: x0, y: y0, width: cropW, height: cropH)) else {
            return nil
        }

        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else {
            return nil
        }
        CGImageDestinationAddImage(destination, cropped, [
            kCGImageDestinationLossyCompressionQuality: quality,
        ] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        let rawCrop = output as Data
        if cropped.width > maxWidth, let scaled = scaledJPEG(rawCrop, width: maxWidth, quality: quality) {
            return scaled
        }
        return (rawCrop, cropped.width, cropped.height)
    }

    // MARK: - Read-Only CDP Selector & Component Introspection Script

    /// Pure read-only function executed via `Runtime.callFunctionOn(..., throwOnSideEffect: true)`
    /// to disambiguate a unique CSS selector and read optional `data-testid` / React / Vue component hints.
    /// Never clicks, focuses, dispatches events, mutates the DOM, or navigates.
    static let readOnlyElementMetadataJS = #"""
    function() {
      const target = this && this.nodeType === 1 ? this : (this && this.parentElement ? this.parentElement : null);
      if (!target) return null;
      const esc = (s) => String(s).replace(/([^A-Za-z0-9_-])/g, '\\$1');
      const isUnique = (sel) => { try { return document.querySelectorAll(sel).length === 1; } catch (_) { return false; } };
      const tag = (target.tagName || 'div').toLowerCase();
      const testID = target.getAttribute('data-testid') || target.getAttribute('data-test') || target.getAttribute('data-cy') || null;
      const role = target.getAttribute('role') || null;
      const aria = target.getAttribute('aria-label') || target.getAttribute('title') || target.getAttribute('alt') || null;

      let componentHint = target.getAttribute('data-component') || target.getAttribute('data-slot') || null;
      if (!componentHint) {
        try {
          let cur = target;
          for (let depth = 0; cur && depth < 4 && !componentHint; depth++, cur = cur.parentElement) {
            const keys = Object.keys(cur);
            const fiberKey = keys.find(k => k.startsWith('__reactFiber$') || k.startsWith('__reactInternalInstance$'));
            if (fiberKey) {
              let f = cur[fiberKey];
              for (let steps = 0; f && steps < 12; steps++, f = f.return) {
                const t = f.type;
                const name = typeof t === 'function' ? (t.displayName || t.name) : (t && typeof t === 'object' ? (t.displayName || (t.render && t.render.name)) : null);
                if (name && /^[A-Z]/.test(name) && name !== 'Fragment' && name !== 'Suspense' && !name.startsWith('Anonymous')) {
                  componentHint = name;
                  break;
                }
              }
            }
            if (!componentHint && cur.__vueParentComponent && cur.__vueParentComponent.type) {
              const vt = cur.__vueParentComponent.type;
              componentHint = vt.name || vt.__name || null;
            }
          }
        } catch (_) {}
      }

      const partFor = (el) => {
        const t = (el.tagName || 'div').toLowerCase();
        if (el.id) {
          const byId = '#' + esc(el.id);
          if (isUnique(byId)) return { sel: byId, done: true };
        }
        for (const attr of ['data-testid', 'data-test', 'data-cy']) {
          const v = el.getAttribute(attr);
          if (v) {
            const byTest = `${t}[${attr}="${v.replace(/\\/g, '\\\\').replace(/"/g, '\\"')}"]`;
            if (isUnique(byTest)) return { sel: byTest, done: true };
          }
        }
        const stableClasses = Array.from(el.classList || []).filter(c => /^[A-Za-z_-][A-Za-z0-9_-]{1,36}$/.test(c)).slice(0, 2);
        let seg = stableClasses.length ? `${t}.${stableClasses.map(esc).join('.')}` : t;
        const parent = el.parentElement;
        if (parent) {
          const sameTag = Array.from(parent.children).filter(c => c.tagName === el.tagName);
          if (sameTag.length > 1) {
            seg += `:nth-of-type(${sameTag.indexOf(el) + 1})`;
          }
        }
        return { sel: seg, done: false };
      };

      const parts = [];
      let cur = target;
      for (let i = 0; cur && cur.nodeType === 1 && i < 8; i++) {
        const p = partFor(cur);
        parts.unshift(p.sel);
        const candidate = parts.join(' > ');
        if (p.done || isUnique(candidate)) break;
        if ((cur.tagName || '').toLowerCase() === 'body') break;
        cur = cur.parentElement;
      }
      const selector = parts.join(' > ') || tag;
      const r = target.getBoundingClientRect ? target.getBoundingClientRect() : null;
      return {
        tagName: tag,
        selector,
        testID,
        componentHint,
        role,
        accessibleName: aria ? String(aria).slice(0, 120) : null,
        rect: r ? { x: r.left, y: r.top, width: r.width, height: r.height } : null
      };
    }
    """#
}
