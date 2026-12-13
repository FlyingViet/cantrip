import Foundation
import ImageIO

/// Live view of an agent-controlled Chrome for remote clients.
///
/// The agent-Chrome MCP server (named `agent_chrome`; `browser` before OpenAI models refused that
/// namespace) records the tab it last worked in to
/// `~/.local/share/agent-browser/active.json` (`targetId`, `url`, `title`, `tool`,
/// `updatedAt`). Clients show a live card under replies whose tool calls used that
/// server (`activity.browser` in history) and ask `/api/v1/browser/frame` for pictures,
/// which `BrowserPreviewCapture` streams from the tab through Chrome DevTools on 127.0.0.1
/// (`browserPreviewCDPPort`, default 9333). View only: nothing here clicks, types or navigates. Frames are
/// held in memory, never written to transcripts, journals or model context.
/// Browser-internal pages (extension popups such as a password manager, chrome://,
/// devtools) are never captured. `browserPreviewEnabled` (default on) turns it off.
enum BrowserPreview {
    /// The server's names in tool calls: `agent_chrome` now, `uber` (which also drives Agent Chrome
    /// and writes the same `active.json`), and `browser` in older history, or as `browser_mcp` when
    /// Cantrip renames a server called `browser` (`MCPBackendConfig.exportName`).
    static let serverNames = ["agent_chrome", "browser", "browser_mcp", "uber"]
    static let enabledKey = "browserPreviewEnabled"
    static let portKey = "browserPreviewCDPPort"
    /// A tab counts as in use for this long after the agent's last browser tool call.
    static let activeSeconds: TimeInterval = 120

    static var stateFile: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/agent-browser/active.json")
    }

    static var isEnabled: Bool {
        UserDefaults.standard.object(forKey: enabledKey) as? Bool ?? true
    }

    static var port: Int {
        let value = UserDefaults.standard.integer(forKey: portKey)
        return (1024...65535).contains(value) ? value : 9333
    }

    /// Copilot names MCP tools `<server>-<tool>`; Claude Code and Cantrip's own
    /// MCP client use `mcp__<server>__<tool>`.
    static func isBrowserTool(_ name: String) -> Bool {
        serverNames.contains { name.hasPrefix($0 + "-") || name.hasPrefix("mcp__\($0)__") }
    }

    /// Pages that must never be shown: password-manager popups/vaults and other extension
    /// pages, Chrome's own pages, devtools and local files.
    static func isPrivate(url: String) -> Bool {
        isPrivateNormalized(url, depth: 0)
    }

    private static func isPrivateNormalized(_ raw: String, depth: Int) -> Bool {
        guard depth <= 4 else { return true }
        let normalized = normalizeURLForPrivacyCheck(raw)
        let lower = normalized.lowercased()
        // Unwrap blob: and filesystem: wrappers so nested private origins cannot bypass checks.
        for wrapper in ["blob:", "filesystem:"] where lower.hasPrefix(wrapper) {
            let inner = String(normalized.dropFirst(wrapper.count))
            guard !inner.isEmpty else { return true }
            return isPrivateNormalized(inner, depth: depth + 1)
        }
        let blockedSchemes = [
            "chrome-extension:", "chrome:", "chrome-untrusted:", "chrome-search:",
            "chrome-native:", "chrome-error:", "devtools:", "file:", "view-source:",
            "javascript:", "moz-extension:", "edge:", "brave:", "vivaldi:", "opera:", "arc:",
        ]
        if blockedSchemes.contains(where: { lower.hasPrefix($0) }) {
            return true
        }
        if lower.hasPrefix("about:") {
            // `about:blank` (and fragment/query variants) is an idle start page, not a private page;
            // all other `about:` pages (about:passwords, about:settings, about:srcdoc) are blocked.
            if lower == "about:blank" || lower.hasPrefix("about:blank#") || lower.hasPrefix("about:blank?") {
                return false
            }
            return true
        }
        return isPrivatePasswordManagerURL(normalized)
    }

    /// Idle/start pages shown when Agent Chrome has no active browsing tab (blank page or the orange
    /// Agent Chrome landing page). These are not shown in the live preview.
    static func isStartPage(url: String, title: String? = nil) -> Bool {
        let trimmed = normalizeURLForPrivacyCheck(url)
        let lower = trimmed.lowercased()
        if trimmed.isEmpty
            || lower == "about:blank"
            || lower.hasPrefix("about:blank#")
            || lower.hasPrefix("about:blank?") {
            return true
        }
        if lower.hasPrefix("data:text/html") {
            if title?.lowercased().contains("agent chrome") == true { return true }
            let decoded = (trimmed.removingPercentEncoding ?? trimmed).lowercased()
            if decoded.contains("agent chrome") { return true }
            if let comma = trimmed.firstIndex(of: ",") {
                let header = trimmed[..<comma].lowercased()
                if header.contains(";base64") {
                    let b64 = String(trimmed[trimmed.index(after: comma)...])
                    if let payload = Data(base64Encoded: b64),
                       let text = String(data: payload, encoding: .utf8)?.lowercased(),
                       text.contains("agent chrome") {
                        return true
                    }
                }
            }
        }
        return false
    }

    static func clampedWidth(_ requested: Int?) -> Int {
        min(max(requested ?? 720, 240), 1920)
    }

    struct State: Codable, Equatable {
        var targetId: String?
        var url: String
        var title: String
        var tool: String?
        var updatedAt: String?
        var policy: String?
    }

    static func readState(from file: URL = stateFile) -> State? {
        guard let data = try? Data(contentsOf: file), data.count <= 64 * 1024 else { return nil }
        return try? JSONDecoder().decode(State.self, from: data)
    }

    static func isActive(_ state: State?, now: Date = Date()) -> Bool {
        guard let state, !isStartPage(url: state.url, title: state.title),
              let stamp = state.updatedAt, let date = ISO8601DateFormatter().date(from: stamp) else { return false }
        return now.timeIntervalSince(date) <= activeSeconds && now.timeIntervalSince(date) >= -60
    }

    /// `GET /api/v1/browser`
    struct Status: Encodable {
        let enabled: Bool
        let active: Bool
        let url: String?
        let title: String?
        let tool: String?
        let updatedAt: String?
        let hidden: Bool
        let inspectable: Bool
        let supportsInspector: Bool

        init(
            enabled: Bool,
            active: Bool,
            url: String?,
            title: String?,
            tool: String?,
            updatedAt: String?,
            hidden: Bool,
            inspectable: Bool? = nil,
            supportsInspector: Bool = true
        ) {
            self.enabled = enabled
            self.active = active
            self.url = url
            self.title = title
            self.tool = tool
            self.updatedAt = updatedAt
            self.hidden = hidden
            self.inspectable = inspectable ?? active
            self.supportsInspector = supportsInspector
        }
    }

    static func status(now: Date = Date()) -> Status {
        let state = readState()
        let isIdleStart = state.map { isStartPage(url: $0.url, title: $0.title) } ?? false
        let hidden = state.map { isPrivate(url: $0.url) || $0.policy == "block" } ?? false
        let active = isEnabled && isActive(state, now: now)
        return Status(
            enabled: isEnabled, active: active,
            url: (hidden || isIdleStart) ? nil : state.map { scrubURL($0.url) },
            title: (hidden || isIdleStart) ? nil : state.map { scrubText($0.title, maxLength: 160) },
            tool: isIdleStart ? nil : state?.tool,
            updatedAt: isIdleStart ? nil : state?.updatedAt,
            hidden: hidden,
            inspectable: active && !hidden && !isIdleStart,
            supportsInspector: true
        )
    }

    /// `GET /api/v1/browser/frame?width=N[&after=SEQ][&onDemand=1]`: a JPEG of the agent's tab (base64 in JSON).
    /// `seq` grows with each new picture; a client that passes it back as `after` gets the next
    /// one as soon as the page changes (or the same picture after `waitSeconds`).
    struct Frame: Encodable {
        let data: Data
        let width: Int
        let height: Int
        let url: String
        let title: String
        let active: Bool
        let capturedAt: String
        let seq: Int
        let viewportWidth: Int?
        let viewportHeight: Int?

        init(
            data: Data,
            width: Int,
            height: Int,
            url: String,
            title: String,
            active: Bool,
            capturedAt: String,
            seq: Int,
            viewportWidth: Int? = nil,
            viewportHeight: Int? = nil
        ) {
            self.data = data
            self.width = width
            self.height = height
            self.url = url
            self.title = title
            self.active = active
            self.capturedAt = capturedAt
            self.seq = seq
            self.viewportWidth = viewportWidth
            self.viewportHeight = viewportHeight
        }
    }

    /// How long a request with `after` waits for a newer picture.
    static let waitSeconds: TimeInterval = 8
    /// The stream from Chrome stops this long after the last request.
    static let idleSeconds: TimeInterval = 10
    /// Chrome sends at most one frame per this interval (about ten a second).
    static let frameInterval: TimeInterval = 0.1

    /// The stream's width: the widest any client asked for recently.
    static func streamWidth(for widths: [Int]) -> Int {
        clampedWidth(widths.max())
    }

    /// Whether a client that asked for `requested` pixels gets a smaller copy of the frame.
    static func shouldScale(frameWidth: Int, requested: Int) -> Bool {
        Double(requested) < Double(frameWidth) * 0.85
    }

    static func jpegSize(_ data: Data) -> (width: Int, height: Int)? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int,
              width > 0, height > 0 else { return nil }
        return (width, height)
    }

    /// The JPEG at most `width` pixels wide, keeping its shape; the original when it's already narrower.
    static func scaledJPEG(_ data: Data, width: Int, quality: Double = 0.72) -> (data: Data, width: Int, height: Int)? {
        guard let size = jpegSize(data), width > 0 else { return nil }
        guard size.width > width else { return (data, size.width, size.height) }
        let longest = (Double(max(size.width, size.height)) * Double(width) / Double(size.width)).rounded()
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: Int(longest),
              ] as CFDictionary) else { return nil }
        let output = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(destination, image, [kCGImageDestinationLossyCompressionQuality: quality] as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return (output as Data, image.width, image.height)
    }

    struct PreviewError: Error {
        let status: Int
        let message: String
    }
}

/// Streams the agent's tab from Chrome while a client is watching and hands every client the
/// newest picture.
///
/// Chrome's screencast (`Page.startScreencast`) sends a frame only when the page repaints and
/// scales it without touching the window. A clipped, scaled `Page.captureScreenshot` (what this
/// used before) makes Chrome re-render the real window at the screenshot's size for every
/// capture, so the agent's Chrome flashed a few times a second while anyone watched. A tab in
/// the background paints nothing, so while the tab is hidden (or the stream has gone quiet) a
/// plain full-tab screenshot fills in; with no clip it doesn't disturb the window either.
/// The stream stops `idleSeconds` after the last request.
actor BrowserPreviewCapture {
    static let shared = BrowserPreviewCapture()

    private struct Shot {
        let seq: Int
        let data: Data
        let width: Int
        let height: Int
        let at: Date
    }

    private struct Target: Decodable {
        let id: String
        let type: String
        let url: String
        let title: String
        let webSocketDebuggerUrl: String?
    }

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 5
        config.connectionProxyDictionary = [:]
        return URLSession(configuration: config)
    }()

    /// DevTools' page list, reread at most twice a second.
    private var targets: (at: Date, list: [Target])?

    // The stream: one DevTools connection to the agent's tab.
    private var socket: URLSessionWebSocketTask?
    private var generation = 0
    private var opening = false
    private var openingWaiters: [CheckedContinuation<Void, Never>] = []
    private var streamTarget: String?
    private var streamURL: String?
    private var streamWidth = 0
    private var streamStarted = Date.distantPast
    private var hidden = false
    private var nextID = 0
    private var replies: [Int: CheckedContinuation<Data, Error>] = [:]
    private var nextAck = Date.distantPast

    // Pictures & viewport metadata.
    private var seq = 0
    private var latest: Shot?
    private var scaled: [Int: Shot] = [:]
    private var lastScreencast: Data?
    private var lastStill: Data?
    private var lastStillAt = Date.distantPast
    private var stillRunning = false
    private var screencastViewport: (width: Double, height: Double)?

    // Read-only inspector state & passive in-memory diagnostics ring buffer (never persisted to disk).
    private var inspectorDomainsEnabled = false
    private var diagnosticsBuffer = BrowserPreview.DiagnosticsRingBuffer()
    private var pendingRequests: [String: (method: String, url: String, at: Date)] = [:]
    private var diagnosticCounter = 0

    // Who's watching.
    private var widths: [(at: Date, width: Int)] = []
    private var lastRequest = Date.distantPast
    private var waiting = 0
    private var idleWatch: Task<Void, Never>?

    /// Whether a stream from Chrome is open, and its width (for tests).
    var isStreaming: Bool { socket != nil }
    var streamingWidth: Int { streamWidth }

    /// Live status including whether Agent Chrome currently has an open non-private page for on-demand inspection.
    func status(now: Date = Date()) async -> BrowserPreview.Status {
        let base = BrowserPreview.status(now: now)
        guard base.enabled else { return base }
        let state = BrowserPreview.readState()
        if isPolicyBlocked(state, targetID: state?.targetId) || (base.hidden && state?.targetId == nil) {
            return BrowserPreview.Status(
                enabled: true,
                active: false,
                url: nil,
                title: nil,
                tool: state?.tool,
                updatedAt: state?.updatedAt,
                hidden: true,
                inspectable: false,
                supportsInspector: true
            )
        }
        do {
            let target = try await currentTarget(state, stopOnMiss: false)
            let liveURL = target.id == streamTarget ? (streamURL ?? target.url) : target.url
            return BrowserPreview.Status(
                enabled: true,
                active: base.active,
                url: BrowserPreview.scrubURL(liveURL),
                title: BrowserPreview.scrubText(target.title, maxLength: 160),
                tool: state?.tool,
                updatedAt: state?.updatedAt,
                hidden: false,
                inspectable: true,
                supportsInspector: true
            )
        } catch let error as BrowserPreview.PreviewError where error.status == 403 {
            return BrowserPreview.Status(
                enabled: true,
                active: false,
                url: nil,
                title: nil,
                tool: state?.tool,
                updatedAt: state?.updatedAt,
                hidden: true,
                inspectable: false,
                supportsInspector: true
            )
        } catch {
            return base
        }
    }

    private func isPolicyBlocked(_ state: BrowserPreview.State?, targetID: String?) -> Bool {
        guard state?.policy == "block" else { return false }
        guard let stateTarget = state?.targetId, !stateTarget.isEmpty else { return true }
        guard let targetID, !targetID.isEmpty else { return true }
        return stateTarget == targetID
    }

    /// The newest picture of the agent's tab. With `after` (the `seq` a client already has), waits
    /// up to `waitSeconds` for a newer one, then returns the newest it has. When `onDemand` is true,
    /// allows inspecting an open non-private Agent Chrome tab even after the turn's active window ended.
    func frame(width requested: Int?, after: Int? = nil, onDemand: Bool = false) async throws -> BrowserPreview.Frame {
        guard BrowserPreview.isEnabled else {
            stopStream()
            diagnosticsBuffer.clear()
            throw BrowserPreview.PreviewError(status: 403, message: "Browser preview is turned off on the Mac.")
        }
        let width = BrowserPreview.clampedWidth(requested)
        let start = Date()
        lastRequest = start
        widths.append((start, width))
        waiting += 1
        defer {
            waiting -= 1
            lastRequest = Date()
            scheduleIdleStop()
        }
        let deadline = start.addingTimeInterval(after == nil ? 2 : BrowserPreview.waitSeconds)
        while true {
            let state = BrowserPreview.readState()
            if !onDemand {
                guard BrowserPreview.isActive(state) else {
                    stopStream()
                    throw BrowserPreview.PreviewError(status: 404, message: "The agent browser isn't active.")
                }
            }
            let target = try await currentTarget(state)
            let recent = Date()
            widths.removeAll { recent.timeIntervalSince($0.at) >= BrowserPreview.idleSeconds }
            try await ensureStream(target, width: BrowserPreview.streamWidth(for: widths.map(\.width) + [width]))
            let now = Date()
            if let shot = latest, shot.seq > (after ?? 0) || now >= deadline {
                return response(shot, width: width, target: target, state: state)
            }
            if now >= deadline {
                throw BrowserPreview.PreviewError(status: 503, message: "The agent browser didn't return a frame.")
            }
            if needsStill(now) {
                await captureStill()
            } else {
                try await Task.sleep(for: .milliseconds(40))
            }
        }
    }

    /// Returns the scrubbed in-memory console & 4xx/5xx network error ring buffer for the current non-private tab.
    func diagnostics(onDemand: Bool = false) async throws -> BrowserPreview.DiagnosticsSnapshot {
        guard BrowserPreview.isEnabled else {
            stopStream()
            diagnosticsBuffer.clear()
            throw BrowserPreview.PreviewError(status: 403, message: "Browser preview is turned off on the Mac.")
        }
        let state = BrowserPreview.readState()
        if !onDemand {
            guard BrowserPreview.isActive(state) else {
                throw BrowserPreview.PreviewError(status: 404, message: "The agent browser isn't active.")
            }
        }
        let target = try await currentTarget(state)
        lastRequest = Date()
        waiting += 1
        defer {
            waiting -= 1
            lastRequest = Date()
            scheduleIdleStop()
        }
        let desiredWidth = streamWidth > 0 ? streamWidth : BrowserPreview.clampedWidth(nil)
        try await ensureStream(target, width: desiredWidth)
        let currentURL = streamURL ?? target.url
        guard !BrowserPreview.isPrivate(url: currentURL),
              !isPolicyBlocked(BrowserPreview.readState(), targetID: target.id) else {
            diagnosticsBuffer.clear()
            stopStream()
            throw BrowserPreview.PreviewError(status: 403, message: "This page is private and isn't shown in the preview.")
        }
        return diagnosticsBuffer.snapshot(
            url: currentURL,
            title: BrowserPreview.scrubText(target.title, maxLength: 160),
            active: BrowserPreview.isActive(state),
            forTarget: target.id
        )
    }

    /// Strictly read-only DOM element inspection at normalized viewport coordinates `(x, y)` in `[0, 1]`.
    /// Runs `DOM.getNodeForLocation`, `DOM.getBoxModel`, `DOM.describeNode`, `DOM.getOuterHTML`, and
    /// `CSS.getComputedStyleForNode` (+ optional side-effect-free `Runtime.callFunctionOn` selector
    /// & component lookup), and returns a padded cropped JPEG around the element.
    func pickElement(
        normalizedX: Double,
        normalizedY: Double,
        onDemand: Bool = true
    ) async throws -> BrowserPreview.PickedElement {
        guard BrowserPreview.isEnabled else {
            stopStream()
            diagnosticsBuffer.clear()
            throw BrowserPreview.PreviewError(status: 403, message: "Browser preview is turned off on the Mac.")
        }
        guard normalizedX.isFinite, normalizedY.isFinite,
              (0.0...1.0).contains(normalizedX), (0.0...1.0).contains(normalizedY) else {
            throw BrowserPreview.PreviewError(status: 400, message: "Coordinates x and y must be between 0 and 1.")
        }
        let state = BrowserPreview.readState()
        if !onDemand {
            guard BrowserPreview.isActive(state) else {
                throw BrowserPreview.PreviewError(status: 404, message: "The agent browser isn't active.")
            }
        }
        let target = try await currentTarget(state)
        lastRequest = Date()
        waiting += 1
        defer {
            waiting -= 1
            lastRequest = Date()
            scheduleIdleStop()
        }
        let desiredWidth = max(streamWidth, 1280)
        try await ensureStream(target, width: desiredWidth)
        try ensureCurrentURLNotPrivate(target: target)

        if !inspectorDomainsEnabled {
            _ = try await call("DOM.enable")
            _ = try await call("CSS.enable")
            _ = try? await call("DOM.getDocument", ["depth": 0])
            inspectorDomainsEnabled = true
        }

        let metrics = try await currentViewportMetrics()
        guard let docPoint = metrics.documentPoint(normalizedX: normalizedX, normalizedY: normalizedY) else {
            throw BrowserPreview.PreviewError(status: 400, message: "Viewport coordinates are not available.")
        }

        let hitResult: [String: Any]
        do {
            hitResult = try await call("DOM.getNodeForLocation", [
                "x": docPoint.x,
                "y": docPoint.y,
                "includeUserAgentShadowDOM": false,
                "ignorePointerEventsNone": false,
            ])
        } catch {
            throw BrowserPreview.PreviewError(status: 404, message: "No DOM element found at that location.")
        }
        guard let rawBackendID = hitResult["backendNodeId"] as? Int, rawBackendID > 0 else {
            throw BrowserPreview.PreviewError(status: 404, message: "No DOM element found at that location.")
        }

        try ensureCurrentURLNotPrivate(target: target)

        // Ensure we inspect an HTML Element node (if hit-testing landed on a #text node, resolve its parentElement).
        let (elementBackendID, describedTag, describedAttrs) = try await resolveElementBackendNode(rawBackendID)

        // Optional side-effect-free selector, component hint & DOM rect enrichment.
        let jsMeta = await readOnlyElementMetadata(backendNodeID: elementBackendID)

        // Box model via CDP `DOM.getBoxModel` (viewport-relative CSS pixels).
        var rect: BrowserPreview.ElementRect?
        if let boxResult = try? await call("DOM.getBoxModel", ["backendNodeId": elementBackendID]),
           let model = boxResult["model"] as? [String: Any],
           let quad = parseDoubleArray(model["border"] ?? model["content"]) {
            rect = BrowserPreview.ViewportMetrics.rect(fromQuad: quad)
        }
        if rect == nil, let jsRect = jsMeta?.rect {
            rect = BrowserPreview.sanitizedElementRect(jsRect)
        }
        let resolvedRect = BrowserPreview.sanitizedElementRect(rect ?? BrowserPreview.ElementRect(
            x: normalizedX * metrics.frameWidth,
            y: normalizedY * metrics.frameHeight,
            width: 0,
            height: 0
        ))
        let normalizedRect = metrics.normalizedRect(for: resolvedRect)

        // Computed layout styles via CDP `CSS.getComputedStyleForNode`.
        var computedStyles: [String: String] = [:]
        if let pushed = try? await call("DOM.pushNodesByBackendIdsToFrontend", ["backendNodeIds": [elementBackendID]]),
           let nodeIDs = pushed["nodeIds"] as? [Int],
           let nodeID = nodeIDs.first, nodeID > 0,
           let cssResult = try? await call("CSS.getComputedStyleForNode", ["nodeId": nodeID]),
           let rawStyles = cssResult["computedStyle"] as? [[String: Any]] {
            computedStyles = BrowserPreview.extractComputedStyles(from: rawStyles)
        }

        // Truncated & scrubbed outerHTML via CDP `DOM.getOuterHTML`.
        let rawHTML = (try? await call("DOM.getOuterHTML", ["backendNodeId": elementBackendID]))?["outerHTML"] as? String ?? ""
        let sanitizedHTML = BrowserPreview.sanitizeOuterHTML(rawHTML)

        try ensureCurrentURLNotPrivate(target: target)

        // Capture a still only if no frame is cached yet (plain full-tab screenshot never flashes Chrome).
        if latest == nil {
            await captureStill()
        }
        try ensureCurrentURLNotPrivate(target: target)
        let crop = latest.flatMap { BrowserPreview.cropJPEG($0.data, normalizedRect: normalizedRect) }

        // Prefer CDP's trusted node description over main-world JS for tagName, strictly validated.
        let tagName = BrowserPreview.sanitizeTagName(
            describedTag.isEmpty || describedTag == "element" ? (jsMeta?.tagName ?? describedTag) : describedTag
        )
        let testID = jsMeta?.testID
            ?? describedAttrs["data-testid"]
            ?? describedAttrs["data-test"]
            ?? describedAttrs["data-cy"]
        let componentHint = jsMeta?.componentHint
            ?? describedAttrs["data-component"]
            ?? describedAttrs["data-slot"]
        let role = jsMeta?.role ?? describedAttrs["role"]
        let accessibleName = jsMeta?.accessibleName
            ?? describedAttrs["aria-label"]
            ?? describedAttrs["title"]
            ?? describedAttrs["alt"]
        let selector = jsMeta?.selector ?? BrowserPreview.fallbackSelector(tagName: tagName, attributes: describedAttrs)

        let currentURL = BrowserPreview.scrubURL(streamURL ?? target.url)
        return BrowserPreview.PickedElement(
            url: currentURL,
            title: BrowserPreview.scrubText(target.title, maxLength: 160),
            viewportWidth: Int(metrics.frameWidth.rounded()),
            viewportHeight: Int(metrics.frameHeight.rounded()),
            selector: BrowserPreview.scrubText(selector, maxLength: 240),
            tagName: tagName,
            testID: testID.map { BrowserPreview.scrubText($0, maxLength: 120) },
            componentHint: componentHint.map { BrowserPreview.scrubText($0, maxLength: 120) },
            role: role.map { BrowserPreview.scrubText($0, maxLength: 60) },
            accessibleName: accessibleName.map { BrowserPreview.scrubText($0, maxLength: 120) },
            outerHTML: sanitizedHTML.html,
            outerHTMLTruncated: sanitizedHTML.truncated,
            rect: resolvedRect,
            normalizedRect: normalizedRect,
            computedStyles: computedStyles,
            cropJPEG: crop?.data,
            cropWidth: crop?.width,
            cropHeight: crop?.height,
            capturedAt: ISO8601DateFormatter().string(from: Date())
        )
    }

    private func ensureCurrentURLNotPrivate(target: Target) throws {
        let current = streamURL ?? target.url
        if BrowserPreview.isPrivate(url: target.url) || BrowserPreview.isPrivate(url: current)
            || isPolicyBlocked(BrowserPreview.readState(), targetID: target.id) {
            diagnosticsBuffer.clear()
            stopStream()
            throw BrowserPreview.PreviewError(status: 403, message: "This page is private and isn't shown in the preview.")
        }
        if BrowserPreview.isStartPage(url: target.url, title: target.title)
            || BrowserPreview.isStartPage(url: current, title: target.title) {
            stopStream()
            throw BrowserPreview.PreviewError(status: 404, message: "No inspectable page is open in Agent Chrome.")
        }
    }

    private func currentViewportMetrics() async throws -> BrowserPreview.ViewportMetrics {
        let metricsResult = (try? await call("Page.getLayoutMetrics")) ?? [:]
        let visual = (metricsResult["cssVisualViewport"] as? [String: Any])
            ?? (metricsResult["visualViewport"] as? [String: Any])
            ?? [:]
        let layout = (metricsResult["cssLayoutViewport"] as? [String: Any])
            ?? (metricsResult["layoutViewport"] as? [String: Any])
            ?? [:]
        let clientW = parseDouble(visual["clientWidth"]) ?? parseDouble(layout["clientWidth"]) ?? 0
        let clientH = parseDouble(visual["clientHeight"]) ?? parseDouble(layout["clientHeight"]) ?? 0
        let scrollX = parseDouble(visual["pageX"]) ?? parseDouble(layout["pageX"]) ?? 0
        let scrollY = parseDouble(visual["pageY"]) ?? parseDouble(layout["pageY"]) ?? 0
        let scale = parseDouble(visual["scale"]) ?? 1
        let zoom = parseDouble(visual["zoom"]) ?? 1
        let frameW = screencastViewport?.width ?? (clientW > 0 ? clientW * zoom : Double(latest?.width ?? 1280))
        let frameH = screencastViewport?.height ?? (clientH > 0 ? clientH * zoom : Double(latest?.height ?? 800))
        return BrowserPreview.ViewportMetrics(
            frameWidth: frameW > 0 ? frameW : 1280,
            frameHeight: frameH > 0 ? frameH : 800,
            scrollX: scrollX,
            scrollY: scrollY,
            scale: scale,
            zoom: zoom
        )
    }

    private func resolveElementBackendNode(_ backendNodeID: Int) async throws -> (Int, String, [String: String]) {
        guard let desc = try? await call("DOM.describeNode", ["backendNodeId": backendNodeID, "depth": 0]),
              let node = desc["node"] as? [String: Any] else {
            return (backendNodeID, "element", [:])
        }
        let nodeType = node["nodeType"] as? Int ?? 1
        if nodeType == 1 {
            let tag = (node["localName"] as? String) ?? (node["nodeName"] as? String) ?? "element"
            let attrs = BrowserPreview.parseCDPAttributes(node["attributes"] as? [String] ?? [])
            return (backendNodeID, tag, attrs)
        }
        // Hit a text or comment node: walk up once to its enclosing Element using read-only Runtime lookup.
        if let resolved = try? await call("DOM.resolveNode", ["backendNodeId": backendNodeID]),
           let obj = resolved["object"] as? [String: Any],
           let objectID = obj["objectId"] as? String {
            defer { Task { _ = try? await self.call("Runtime.releaseObject", ["objectId": objectID]) } }
            if let parentRes = try? await call("Runtime.callFunctionOn", [
                "objectId": objectID,
                "functionDeclaration": "function() { return this && this.parentElement ? this.parentElement : null; }",
                "returnByValue": false,
                "silent": true,
                "throwOnSideEffect": true,
                "userGesture": false,
                "awaitPromise": false,
            ]),
               let parentObj = parentRes["result"] as? [String: Any],
               let parentObjID = parentObj["objectId"] as? String {
                defer { Task { _ = try? await self.call("Runtime.releaseObject", ["objectId": parentObjID]) } }
                if let parentDesc = try? await call("DOM.describeNode", ["objectId": parentObjID, "depth": 0]),
                   let parentNode = parentDesc["node"] as? [String: Any],
                   let parentBackendID = parentNode["backendNodeId"] as? Int, parentBackendID > 0 {
                    let tag = (parentNode["localName"] as? String) ?? (parentNode["nodeName"] as? String) ?? "element"
                    let attrs = BrowserPreview.parseCDPAttributes(parentNode["attributes"] as? [String] ?? [])
                    return (parentBackendID, tag, attrs)
                }
            }
        }
        return (backendNodeID, "element", [:])
    }

    private struct JSElementMetadata {
        let tagName: String?
        let selector: String?
        let testID: String?
        let componentHint: String?
        let role: String?
        let accessibleName: String?
        let rect: BrowserPreview.ElementRect?
    }

    private func readOnlyElementMetadata(backendNodeID: Int) async -> JSElementMetadata? {
        guard let resolved = try? await call("DOM.resolveNode", ["backendNodeId": backendNodeID]),
              let obj = resolved["object"] as? [String: Any],
              let objectID = obj["objectId"] as? String else { return nil }
        defer { Task { _ = try? await self.call("Runtime.releaseObject", ["objectId": objectID]) } }
        guard let res = try? await call("Runtime.callFunctionOn", [
            "objectId": objectID,
            "functionDeclaration": BrowserPreview.readOnlyElementMetadataJS,
            "returnByValue": true,
            "silent": true,
            "throwOnSideEffect": true,
            "userGesture": false,
            "awaitPromise": false,
        ]),
              let resultObj = res["result"] as? [String: Any],
              let value = resultObj["value"] as? [String: Any] else { return nil }
        var rect: BrowserPreview.ElementRect?
        if let r = value["rect"] as? [String: Any],
           let x = parseDouble(r["x"]), let y = parseDouble(r["y"]),
           let w = parseDouble(r["width"]), let h = parseDouble(r["height"]) {
            rect = BrowserPreview.ElementRect(x: x, y: y, width: max(0, w), height: max(0, h))
        }
        return JSElementMetadata(
            tagName: value["tagName"] as? String,
            selector: value["selector"] as? String,
            testID: value["testID"] as? String,
            componentHint: value["componentHint"] as? String,
            role: value["role"] as? String,
            accessibleName: value["accessibleName"] as? String,
            rect: rect
        )
    }

    private func parseDouble(_ raw: Any?) -> Double? {
        if let d = raw as? Double, d.isFinite { return d }
        if let n = raw as? NSNumber {
            let d = n.doubleValue
            return d.isFinite ? d : nil
        }
        return nil
    }

    private func parseDoubleArray(_ raw: Any?) -> [Double]? {
        guard let arr = raw as? [Any] else { return nil }
        let doubles = arr.compactMap(parseDouble)
        return doubles.count == arr.count ? doubles : nil
    }

    private func response(_ shot: Shot, width: Int, target: Target, state: BrowserPreview.State?) -> BrowserPreview.Frame {
        var picture = shot
        if BrowserPreview.shouldScale(frameWidth: shot.width, requested: width) {
            if let cached = scaled[width], cached.seq == shot.seq {
                picture = cached
            } else if let small = BrowserPreview.scaledJPEG(shot.data, width: width) {
                picture = Shot(seq: shot.seq, data: small.data, width: small.width, height: small.height, at: shot.at)
                scaled[width] = picture
            }
        }
        let liveURL = target.id == streamTarget ? (streamURL ?? target.url) : target.url
        return BrowserPreview.Frame(
            data: picture.data,
            width: picture.width,
            height: picture.height,
            url: BrowserPreview.scrubURL(liveURL),
            title: BrowserPreview.scrubText(target.title, maxLength: 160),
            active: BrowserPreview.isActive(state),
            capturedAt: ISO8601DateFormatter().string(from: shot.at),
            seq: shot.seq,
            viewportWidth: screencastViewport.map { Int($0.width.rounded()) },
            viewportHeight: screencastViewport.map { Int($0.height.rounded()) }
        )
    }

    // MARK: - Target

    private func currentTarget(_ state: BrowserPreview.State?, stopOnMiss: Bool = true) async throws -> Target {
        let list = try await pages(stopOnError: stopOnMiss)
        let target: Target
        if let wanted = state?.targetId, let exact = list.first(where: { $0.id == wanted }) {
            target = exact
        } else if let first = list.first(where: { !BrowserPreview.isStartPage(url: $0.url, title: $0.title) }) {
            target = first
        } else {
            if stopOnMiss { stopStream() }
            throw BrowserPreview.PreviewError(status: 404, message: "The agent browser isn't active.")
        }
        let navigatedURL = target.id == streamTarget ? (streamURL ?? target.url) : target.url
        if BrowserPreview.isStartPage(url: target.url, title: target.title)
            || BrowserPreview.isStartPage(url: navigatedURL, title: target.title) {
            if stopOnMiss { stopStream() }
            throw BrowserPreview.PreviewError(status: 404, message: "The agent browser isn't active.")
        }
        let navigatedPrivate = target.id == streamTarget && BrowserPreview.isPrivate(url: streamURL ?? "")
        if BrowserPreview.isPrivate(url: target.url) || navigatedPrivate
            || isPolicyBlocked(state, targetID: target.id) {
            diagnosticsBuffer.clear()
            if stopOnMiss { stopStream() }
            throw BrowserPreview.PreviewError(status: 403, message: "This page is private and isn't shown in the preview.")
        }
        return target
    }

    private func pages(stopOnError: Bool = true) async throws -> [Target] {
        if let targets, Date().timeIntervalSince(targets.at) < 0.5 { return targets.list }
        guard let url = URL(string: "http://127.0.0.1:\(BrowserPreview.port)/json/list") else {
            throw BrowserPreview.PreviewError(status: 500, message: "Bad DevTools port.")
        }
        do {
            let (data, _) = try await session.data(from: url)
            let list = try JSONDecoder().decode([Target].self, from: data)
                .filter { $0.type == "page" && $0.webSocketDebuggerUrl != nil }
            targets = (Date(), list)
            return list
        } catch {
            targets = nil
            if stopOnError { stopStream() }
            throw BrowserPreview.PreviewError(status: 503, message: "The agent browser isn't running.")
        }
    }

    // MARK: - Stream

    private func waitUntilNotOpening() async {
        while opening {
            await withCheckedContinuation { continuation in
                openingWaiters.append(continuation)
            }
        }
    }

    private func finishOpening() {
        opening = false
        let waiters = openingWaiters
        openingWaiters.removeAll()
        for waiter in waiters { waiter.resume() }
    }

    private func ensureStream(_ target: Target, width: Int) async throws {
        await waitUntilNotOpening()
        if socket != nil, streamTarget == target.id {
            // A wider view opened, or the last one closed a while ago: ask Chrome for that size.
            guard width > streamWidth || BrowserPreview.shouldScale(frameWidth: streamWidth, requested: width) else { return }
            opening = true
            defer { finishOpening() }
            do { try await startScreencast(width: width) } catch {
                stopStream()
                throw error
            }
            return
        }
        opening = true
        defer { finishOpening() }
        stopStream()
        diagnosticsBuffer.resetIfTargetChanged(target.id)
        pendingRequests.removeAll()
        guard let address = target.webSocketDebuggerUrl.flatMap(URL.init(string:)),
              address.host == "127.0.0.1" || address.host == "localhost" else {
            throw BrowserPreview.PreviewError(status: 503, message: "The agent browser isn't reachable.")
        }
        let socket = session.webSocketTask(with: address)
        socket.maximumMessageSize = 16 * 1024 * 1024
        socket.resume()
        self.socket = socket
        streamTarget = target.id
        streamURL = target.url
        streamStarted = Date()
        let generation = self.generation
        Task { await self.read(socket, generation: generation) }
        do {
            _ = try await call("Page.enable")
            // Passive read-only observers for console/exception, browser log, & 4xx/5xx network errors.
            _ = try? await call("Runtime.enable")
            _ = try? await call("Network.enable")
            _ = try? await call("Log.enable")
            try await startScreencast(width: width)
        } catch {
            stopStream()
            throw error as? BrowserPreview.PreviewError
                ?? BrowserPreview.PreviewError(status: 503, message: "The agent browser isn't reachable.")
        }
    }

    private func startScreencast(width: Int) async throws {
        if streamWidth > 0 {
            _ = try? await call("Page.stopScreencast")
            // The next picture is the new size.
            latest = nil
            scaled = [:]
            lastStill = nil
        }
        streamWidth = width
        lastScreencast = nil
        _ = try await call("Page.startScreencast", [
            "format": "jpeg", "quality": 70, "maxWidth": width, "maxHeight": 4096, "everyNthFrame": 1,
        ])
    }

    private func stopStream() {
        generation += 1
        socket?.cancel(with: .normalClosure, reason: nil)
        socket = nil
        streamTarget = nil
        streamURL = nil
        streamWidth = 0
        hidden = false
        inspectorDomainsEnabled = false
        screencastViewport = nil
        pendingRequests.removeAll()
        latest = nil
        scaled = [:]
        lastScreencast = nil
        lastStill = nil
        lastStillAt = .distantPast
        nextAck = .distantPast
        let pending = replies
        replies = [:]
        for reply in pending.values {
            reply.resume(throwing: BrowserPreview.PreviewError(status: 503, message: "The agent browser isn't reachable."))
        }
    }

    /// One watcher while the stream runs: stops it `idleSeconds` after the last request.
    private func scheduleIdleStop() {
        guard idleWatch == nil else { return }
        idleWatch = Task {
            while socket != nil {
                try? await Task.sleep(for: .seconds(1))
                if waiting == 0, Date().timeIntervalSince(lastRequest) >= BrowserPreview.idleSeconds {
                    stopStream()
                }
            }
            idleWatch = nil
        }
    }

    private func read(_ socket: URLSessionWebSocketTask, generation: Int) async {
        while true {
            let message: URLSessionWebSocketTask.Message
            do { message = try await socket.receive() } catch { break }
            guard generation == self.generation else { return }
            switch message {
            case .string(let text): handle(Data(text.utf8))
            case .data(let data): handle(data)
            @unknown default: continue
            }
        }
        if generation == self.generation { stopStream() }
    }

    private func handle(_ message: Data) {
        guard let object = try? JSONSerialization.jsonObject(with: message) as? [String: Any] else { return }
        if let id = object["id"] as? Int {
            replies.removeValue(forKey: id)?.resume(returning: message)
            return
        }
        let params = object["params"] as? [String: Any] ?? [:]
        switch object["method"] as? String {
        case "Page.screencastFrame":
            if let sessionID = params["sessionId"] as? Int { acknowledge(sessionID) }
            if let metadata = params["metadata"] as? [String: Any],
               let dw = parseDouble(metadata["deviceWidth"]),
               let dh = parseDouble(metadata["deviceHeight"]),
               dw > 0, dh > 0 {
                screencastViewport = (dw, dh)
            }
            guard let base64 = params["data"] as? String, let data = Data(base64Encoded: base64),
                  data != lastScreencast else { return }
            lastScreencast = data
            publish(data)
        case "Page.screencastVisibilityChanged":
            hidden = !(params["visible"] as? Bool ?? true)
        case "Page.frameNavigated":
            if let frame = params["frame"] as? [String: Any], let url = frame["url"] as? String {
                if BrowserPreview.isPrivate(url: url) {
                    // Main or embedded child frame navigated to a private/extension/password-manager URL: stop & wipe immediately.
                    diagnosticsBuffer.clear()
                    stopStream()
                } else if frame["parentId"] == nil {
                    if BrowserPreview.isStartPage(url: url) {
                        diagnosticsBuffer.clear()
                        stopStream()
                    } else if url != streamURL {
                        streamURL = url
                        // Never serve a cached JPEG or diagnostics from the previous page after navigation.
                        latest = nil
                        scaled = [:]
                        lastScreencast = nil
                        lastStill = nil
                        diagnosticsBuffer.clear()
                        pendingRequests.removeAll()
                    }
                }
            }
        case "Runtime.consoleAPICalled":
            handleConsoleEvent(params)
        case "Runtime.exceptionThrown":
            handleExceptionEvent(params)
        case "Log.entryAdded":
            handleLogEntryAdded(params)
        case "Network.requestWillBeSent":
            handleNetworkRequestWillBeSent(params)
        case "Network.responseReceived":
            handleNetworkResponseReceived(params)
        case "Network.loadingFailed":
            handleNetworkLoadingFailed(params)
        case "Network.loadingFinished":
            if let requestID = params["requestId"] as? String {
                pendingRequests.removeValue(forKey: requestID)
            }
        case "Inspector.detached", "Inspector.targetCrashed":
            stopStream()
        default:
            break
        }
    }

    private var canRecordDiagnostics: Bool {
        guard let target = streamTarget, let url = streamURL,
              !BrowserPreview.isPrivate(url: url),
              !BrowserPreview.isStartPage(url: url),
              !isPolicyBlocked(BrowserPreview.readState(), targetID: target) else { return false }
        return true
    }

    private func nextDiagnosticID() -> String {
        diagnosticCounter += 1
        return "diag-\(diagnosticCounter)"
    }

    private func handleConsoleEvent(_ params: [String: Any]) {
        guard canRecordDiagnostics, let targetID = streamTarget else { return }
        let rawType = (params["type"] as? String ?? "").lowercased()
        guard rawType == "error" || rawType == "warning" else { return }
        let args = params["args"] as? [[String: Any]] ?? []
        let parts: [String] = args.compactMap { arg in
            if let val = arg["value"] {
                if let str = val as? String { return str }
                if let num = val as? NSNumber { return num.stringValue }
            }
            if let desc = arg["description"] as? String, !desc.isEmpty { return desc }
            if let unserializable = arg["unserializableValue"] as? String, !unserializable.isEmpty { return unserializable }
            return nil
        }
        let message = BrowserPreview.scrubText(parts.joined(separator: " "))
        guard !message.isEmpty else { return }
        let source = formatTopCallFrame(params["stackTrace"] as? [String: Any])
        diagnosticsBuffer.append(
            BrowserPreview.DiagnosticEntry(
                id: nextDiagnosticID(),
                kind: "console",
                level: rawType == "warning" ? "warning" : "error",
                message: message,
                source: source,
                method: nil,
                statusCode: nil,
                timestamp: ISO8601DateFormatter().string(from: Date())
            ),
            forTarget: targetID
        )
    }

    private func handleExceptionEvent(_ params: [String: Any]) {
        guard canRecordDiagnostics, let targetID = streamTarget,
              let details = params["exceptionDetails"] as? [String: Any] else { return }
        let headline = details["text"] as? String ?? "Uncaught exception"
        let exceptionObj = details["exception"] as? [String: Any]
        let detailText = (exceptionObj?["description"] as? String)
            ?? (exceptionObj?["value"] as? String)
            ?? ""
        let combined = detailText.isEmpty || detailText.contains(headline) ? (detailText.isEmpty ? headline : detailText)
            : "\(headline): \(detailText)"
        let message = BrowserPreview.scrubText(combined)
        guard !message.isEmpty else { return }
        let source = formatTopCallFrame(details["stackTrace"] as? [String: Any])
            ?? formatExceptionLocation(details)
        diagnosticsBuffer.append(
            BrowserPreview.DiagnosticEntry(
                id: nextDiagnosticID(),
                kind: "exception",
                level: "error",
                message: message,
                source: source,
                method: nil,
                statusCode: nil,
                timestamp: ISO8601DateFormatter().string(from: Date())
            ),
            forTarget: targetID
        )
    }

    private func handleLogEntryAdded(_ params: [String: Any]) {
        guard canRecordDiagnostics, let targetID = streamTarget,
              let entry = params["entry"] as? [String: Any] else { return }
        let rawLevel = (entry["level"] as? String ?? "").lowercased()
        guard rawLevel == "error" || rawLevel == "warning" else { return }
        let rawSource = (entry["source"] as? String ?? "").lowercased()
        let rawURL = entry["url"] as? String
        if let rawURL, BrowserPreview.isPrivate(url: rawURL) { return }
        let scrubbedURL = rawURL.map { BrowserPreview.scrubURL($0) }
        let text = BrowserPreview.scrubText(entry["text"] as? String ?? "")
        guard !text.isEmpty else { return }
        let kind = rawSource == "network" ? "network" : "console"
        // Avoid duplicating a network error already recorded live by Network.responseReceived/loadingFailed.
        if kind == "network", let scrubbedURL, !scrubbedURL.isEmpty,
           diagnosticsBuffer.entries.suffix(5).contains(where: { $0.kind == "network" && $0.source == scrubbedURL }) {
            return
        }
        var statusCode: Int?
        if kind == "network",
           let match = text.range(of: #"\b([45]\d{2})\b"#, options: .regularExpression) {
            statusCode = Int(text[match])
        }
        diagnosticsBuffer.append(
            BrowserPreview.DiagnosticEntry(
                id: nextDiagnosticID(),
                kind: kind,
                level: rawLevel == "warning" ? "warning" : "error",
                message: text,
                source: (scrubbedURL?.isEmpty == false) ? scrubbedURL : nil,
                method: nil,
                statusCode: statusCode,
                timestamp: ISO8601DateFormatter().string(from: Date())
            ),
            forTarget: targetID
        )
    }

    private func handleNetworkRequestWillBeSent(_ params: [String: Any]) {
        guard canRecordDiagnostics,
              let requestID = params["requestId"] as? String,
              let request = params["request"] as? [String: Any],
              let rawURL = request["url"] as? String,
              !BrowserPreview.isPrivate(url: rawURL) else { return }
        // Keep only method and scrubbed URL (never headers, cookies, or POST bodies).
        let method = (request["method"] as? String ?? "GET").uppercased()
        if pendingRequests.count >= 200 {
            let sorted = pendingRequests.sorted { $0.value.at < $1.value.at }
            for item in sorted.prefix(50) { pendingRequests.removeValue(forKey: item.key) }
        }
        pendingRequests[requestID] = (method, BrowserPreview.scrubURL(rawURL), Date())
    }

    private func handleNetworkResponseReceived(_ params: [String: Any]) {
        guard canRecordDiagnostics, let targetID = streamTarget,
              let requestID = params["requestId"] as? String,
              let response = params["response"] as? [String: Any] else { return }
        let pending = pendingRequests.removeValue(forKey: requestID)
        let status = response["status"] as? Int ?? 0
        guard (400...599).contains(status) else { return }
        let rawURL = (response["url"] as? String) ?? pending?.url ?? ""
        guard !BrowserPreview.isPrivate(url: rawURL) else { return }
        let scrubbedURL = BrowserPreview.scrubURL(rawURL)
        let method = pending?.method ?? "GET"
        let statusText = BrowserPreview.scrubText(response["statusText"] as? String ?? "", maxLength: 80)
        let summary = statusText.isEmpty
            ? "\(method) \(status) — \(scrubbedURL)"
            : "\(method) \(status) \(statusText) — \(scrubbedURL)"
        diagnosticsBuffer.append(
            BrowserPreview.DiagnosticEntry(
                id: nextDiagnosticID(),
                kind: "network",
                level: status >= 500 ? "error" : "warning",
                message: BrowserPreview.scrubText(summary),
                source: scrubbedURL.isEmpty ? nil : scrubbedURL,
                method: method,
                statusCode: status,
                timestamp: ISO8601DateFormatter().string(from: Date())
            ),
            forTarget: targetID
        )
    }

    private func handleNetworkLoadingFailed(_ params: [String: Any]) {
        guard canRecordDiagnostics, let targetID = streamTarget,
              let requestID = params["requestId"] as? String else { return }
        let pending = pendingRequests.removeValue(forKey: requestID)
        if params["canceled"] as? Bool == true { return }
        let errorText = params["errorText"] as? String ?? "Network request failed"
        let blocked = params["blockedReason"] as? String
        let method = pending?.method ?? "GET"
        let source = pending?.url
        let reason = blocked.map { "\(errorText) (\($0))" } ?? errorText
        let summary = source.map { "\(method) failed: \(reason) — \($0)" } ?? "\(method) failed: \(reason)"
        diagnosticsBuffer.append(
            BrowserPreview.DiagnosticEntry(
                id: nextDiagnosticID(),
                kind: "network",
                level: "error",
                message: BrowserPreview.scrubText(summary),
                source: source,
                method: method,
                statusCode: nil,
                timestamp: ISO8601DateFormatter().string(from: Date())
            ),
            forTarget: targetID
        )
    }

    private func formatTopCallFrame(_ stackTrace: [String: Any]?) -> String? {
        guard let frames = stackTrace?["callFrames"] as? [[String: Any]],
              let first = frames.first,
              let rawURL = first["url"] as? String, !rawURL.isEmpty,
              !BrowserPreview.isPrivate(url: rawURL) else { return nil }
        let scrubbed = BrowserPreview.scrubURL(rawURL, maxLength: 200)
        if let line = first["lineNumber"] as? Int {
            let col = first["columnNumber"] as? Int
            return col.map { "\(scrubbed):\(line + 1):\($0 + 1)" } ?? "\(scrubbed):\(line + 1)"
        }
        return scrubbed
    }

    private func formatExceptionLocation(_ details: [String: Any]) -> String? {
        guard let rawURL = details["url"] as? String, !rawURL.isEmpty,
              !BrowserPreview.isPrivate(url: rawURL) else { return nil }
        let scrubbed = BrowserPreview.scrubURL(rawURL, maxLength: 200)
        if let line = details["lineNumber"] as? Int {
            return "\(scrubbed):\(line + 1)"
        }
        return scrubbed
    }

    /// Acknowledges a frame (Chrome sends the next one only after that), at most one per `frameInterval`.
    private func acknowledge(_ sessionID: Int) {
        let at = max(Date(), nextAck)
        nextAck = at.addingTimeInterval(BrowserPreview.frameInterval)
        let generation = self.generation
        Task {
            let delay = at.timeIntervalSinceNow
            if delay > 0 { try? await Task.sleep(for: .seconds(delay)) }
            guard generation == self.generation, let socket else { return }
            nextID += 1
            let body = #"{"id":\#(nextID),"method":"Page.screencastFrameAck","params":{"sessionId":\#(sessionID)}}"#
            socket.send(.string(body)) { _ in }
        }
    }

    private func publish(_ data: Data) {
        guard let target = streamTarget, let url = streamURL,
              !BrowserPreview.isPrivate(url: url),
              !BrowserPreview.isStartPage(url: url),
              !isPolicyBlocked(BrowserPreview.readState(), targetID: target),
              let size = BrowserPreview.jpegSize(data) else { return }
        seq += 1
        latest = Shot(seq: seq, data: data, width: size.width, height: size.height, at: Date())
        scaled = [:]
    }

    /// A tab in the background paints no screencast frames (Chrome says so with
    /// `Page.screencastVisibilityChanged`): take plain screenshots instead.
    private func needsStill(_ now: Date) -> Bool {
        guard socket != nil, !stillRunning, now.timeIntervalSince(lastStillAt) >= 0.4 else { return false }
        if hidden { return true }
        // No picture yet and none coming from the stream: don't keep the client waiting.
        return latest == nil && now.timeIntervalSince(streamStarted) >= 0.4
    }

    private func captureStill() async {
        stillRunning = true
        defer { stillRunning = false }
        lastStillAt = Date()
        let generation = self.generation
        guard let result = try? await call("Page.captureScreenshot", ["format": "jpeg", "quality": 70]),
              generation == self.generation,
              let base64 = result["data"] as? String, let data = Data(base64Encoded: base64), !data.isEmpty,
              data != lastStill else { return }
        lastStill = data
        publish(BrowserPreview.scaledJPEG(data, width: streamWidth)?.data ?? data)
    }

    private func call(_ method: String, _ params: [String: Any] = [:]) async throws -> [String: Any] {
        guard let socket else {
            throw BrowserPreview.PreviewError(status: 503, message: "The agent browser isn't reachable.")
        }
        nextID += 1
        let id = nextID
        let body = try JSONSerialization.data(withJSONObject: ["id": id, "method": method, "params": params])
        let text = String(decoding: body, as: UTF8.self)
        let message: Data = try await withCheckedThrowingContinuation { continuation in
            replies[id] = continuation
            socket.send(.string(text)) { error in
                guard let error else { return }
                Task { await self.fail(id, error) }
            }
            Task {
                try? await Task.sleep(for: .seconds(5))
                fail(id, BrowserPreview.PreviewError(status: 504, message: "The agent browser took too long to answer."))
            }
        }
        guard let object = try JSONSerialization.jsonObject(with: message) as? [String: Any] else { return [:] }
        if let error = object["error"] as? [String: Any] {
            throw BrowserPreview.PreviewError(status: 503, message: "DevTools: \(error["message"] as? String ?? "error")")
        }
        return object["result"] as? [String: Any] ?? [:]
    }

    private func fail(_ id: Int, _ error: Error) {
        replies.removeValue(forKey: id)?.resume(throwing: error)
    }
}
