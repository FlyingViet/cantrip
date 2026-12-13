import Foundation
import ImageIO

private var failures = 0

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) {
    if !condition() {
        failures += 1
        fputs("FAIL: \(message)\n", stderr)
    }
}

// MARK: Tool names from each backend

expect(BrowserPreview.isBrowserTool("agent_chrome-click"), "Copilot naming")
expect(BrowserPreview.isBrowserTool("mcp__agent_chrome__page_read"), "Claude / Cantrip MCP naming")
expect(BrowserPreview.isBrowserTool("browser_mcp-screenshot"), "a server called browser, as Cantrip exports it")
expect(!BrowserPreview.isBrowserTool("agent_chromecast-play"), "other server with a similar prefix")
expect(BrowserPreview.isBrowserTool("browser-click"), "legacy Copilot naming in older history")
expect(BrowserPreview.isBrowserTool("mcp__browser__page_read"), "legacy Claude naming in older history")
expect(!BrowserPreview.isBrowserTool("browsers-click"), "other server with a similar prefix")
expect(BrowserPreview.isBrowserTool("uber-uber_eats_search"), "Uber MCP Copilot naming")
expect(BrowserPreview.isBrowserTool("mcp__uber__uber_eats_menu"), "Uber MCP Claude / Cantrip naming")
expect(!BrowserPreview.isBrowserTool("ubers-status"), "other server with a similar prefix to uber")
expect(!BrowserPreview.isBrowserTool("uber_eats-search"), "other server with uber_ prefix")
expect(!BrowserPreview.isBrowserTool("mcp__personal__mail_search"), "other MCP server")
expect(!BrowserPreview.isBrowserTool("bash"), "built-in tool")

// MARK: Private pages are never shown

for url in ["chrome-extension://abc/popup/index.html", "CHROME://settings", "devtools://devtools/x", "file:///etc/hosts",
            "view-source:https://example.com", "chrome-untrusted://print"] {
    expect(BrowserPreview.isPrivate(url: url), "private: \(url)")
}
for url in ["https://example.com", "data:text/html,hi", "about:blank"] {
    expect(!BrowserPreview.isPrivate(url: url), "shown: \(url)")
}

// MARK: Start / idle pages are never active

let agentChromeStart = "data:text/html;charset=utf-8,%3C%21doctype%20html%3E%3Ctitle%3E%F0%9F%A4%96%20AGENT%20CHROME%3C/title%3E"
expect(BrowserPreview.isStartPage(url: ""), "empty url is idle")
expect(BrowserPreview.isStartPage(url: "about:blank"), "about:blank is idle")
expect(BrowserPreview.isStartPage(url: agentChromeStart, title: "🤖 AGENT CHROME"), "orange start page is idle")
expect(BrowserPreview.isStartPage(url: "data:text/html,<h1>Agent Chrome</h1>"), "decoded start page is idle")
expect(!BrowserPreview.isStartPage(url: "data:text/html,live", title: "Live test"), "non-start data URL is allowed")
expect(!BrowserPreview.isStartPage(url: "https://example.com", title: "Example"), "normal website is allowed")

// MARK: Width limits

expect(BrowserPreview.clampedWidth(nil) == 720, "default width")
expect(BrowserPreview.clampedWidth(10) == 240, "minimum width")
expect(BrowserPreview.clampedWidth(99_999) == 1920, "maximum width")

// MARK: Stream width and scaling

expect(BrowserPreview.streamWidth(for: []) == 720, "no requests: default width")
expect(BrowserPreview.streamWidth(for: [560, 1600, 960]) == 1600, "widest recent request")
expect(BrowserPreview.streamWidth(for: [5_000]) == 1920, "clamped")
expect(!BrowserPreview.shouldScale(frameWidth: 1440, requested: 1440), "same width")
expect(!BrowserPreview.shouldScale(frameWidth: 1440, requested: 1300), "close enough: no re-encode")
expect(BrowserPreview.shouldScale(frameWidth: 1440, requested: 960), "card on a wide stream")

private func jpeg(width: Int, height: Int) -> Data {
    let context = CGContext(data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: 0,
                            space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    context.setFillColor(CGColor(red: 1, green: 0.5, blue: 0, alpha: 1))
    context.fill(CGRect(x: 0, y: 0, width: width, height: height))
    let output = NSMutableData()
    let destination = CGImageDestinationCreateWithData(output, "public.jpeg" as CFString, 1, nil)!
    CGImageDestinationAddImage(destination, context.makeImage()!, nil)
    CGImageDestinationFinalize(destination)
    return output as Data
}

do {
    let wide = jpeg(width: 1440, height: 1000)
    let size = BrowserPreview.jpegSize(wide)
    expect(size?.width == 1440 && size?.height == 1000, "JPEG size: \(String(describing: size))")
    expect(BrowserPreview.jpegSize(Data("not a jpeg".utf8)) == nil, "not a JPEG")
    let small = BrowserPreview.scaledJPEG(wide, width: 960)
    expect(small?.width == 960 && small?.height == 667, "scaled keeps the shape: \(String(describing: small.map { ($0.width, $0.height) }))")
    expect(small.flatMap { BrowserPreview.jpegSize($0.data) }?.width == 960, "scaled data is a 960-wide JPEG")
    let tall = BrowserPreview.scaledJPEG(jpeg(width: 800, height: 1600), width: 400)
    expect(tall?.width == 400 && tall?.height == 800, "portrait scales by width: \(String(describing: tall.map { ($0.width, $0.height) }))")
    let same = BrowserPreview.scaledJPEG(wide, width: 1920)
    expect(same?.data == wide && same?.width == 1440, "never scaled up")
}

// MARK: Frame JSON

do {
    let frame = BrowserPreview.Frame(data: Data([1, 2, 3]), width: 10, height: 5, url: "https://example.com", title: "Example",
                                     active: true, capturedAt: "2026-11-03T20:00:00Z", seq: 42)
    let object = try JSONSerialization.jsonObject(with: JSONEncoder().encode(frame)) as? [String: Any]
    expect(object?["seq"] as? Int == 42, "seq in the JSON")
    expect(object?["data"] as? String == "AQID", "data is base64")
} catch {
    expect(false, "frame JSON threw \(error)")
}

// MARK: State file and activity window

do {
    let dir = FileManager.default.temporaryDirectory.appendingPathComponent("browser-preview-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let file = dir.appendingPathComponent("active.json")
    expect(BrowserPreview.readState(from: file) == nil, "missing file")
    try Data("not json".utf8).write(to: file)
    expect(BrowserPreview.readState(from: file) == nil, "invalid JSON")
    let now = Date(timeIntervalSince1970: 1_793_300_000)
    let stamp = ISO8601DateFormatter().string(from: now.addingTimeInterval(-30))
    try Data(#"{"targetId":"T1","url":"https://example.com/","title":"Example","tool":"click","updatedAt":"\#(stamp)","policy":"allow"}"#.utf8).write(to: file)
    let state = BrowserPreview.readState(from: file)
    expect(state?.targetId == "T1" && state?.title == "Example", "parsed state: \(String(describing: state))")
    expect(BrowserPreview.isActive(state, now: now), "30 s ago is active")
    expect(!BrowserPreview.isActive(state, now: now.addingTimeInterval(200)), "230 s ago is idle")
    expect(!BrowserPreview.isActive(nil, now: now), "no state is idle")
    var startState = state
    startState?.url = agentChromeStart
    startState?.title = "🤖 AGENT CHROME"
    expect(!BrowserPreview.isActive(startState, now: now), "orange start page is never active")
    var blankState = state
    blankState?.url = "about:blank"
    expect(!BrowserPreview.isActive(blankState, now: now), "about:blank is never active")
    var old = state
    old?.updatedAt = nil
    expect(!BrowserPreview.isActive(old, now: now), "no timestamp is idle")
} catch {
    expect(false, "state file test threw \(error)")
}

// MARK: Password manager & URL canonicalization privacy guards

for url in [
    "  chrome://settings",
    "\u{FEFF}chrome://settings",
    "ch\trome://settings",
    "https://vault.bitwarden.com/#/vault",
    "https://vault.bitwarden.com./#/vault",
    "https://my.1password.com/vaults/all",
    "https://my.1password.com./vaults",
    "https://my.1password.eu/vaults",
    "https://my.1password.ca/vaults",
    "https://team.1password.com/signin",
    "https://passwords.google.com/",
    "https://www.icloud.com/passwords/",
    "https://www.icloud.com//passwords",
    "https://www.icloud.com/./passwords",
    "https://pass.proton.me/",
    "blob:https://vault.bitwarden.com/1234-5678",
    "blob:chrome-extension://abc/popup.html",
    "filesystem:https://vault.bitwarden.com/temporary/export.json",
    "about:passwords",
    "about:srcdoc",
    "javascript:alert(1)",
    "moz-extension://abc/popup.html",
] {
    expect(BrowserPreview.isPrivate(url: url), "private blocked: \(url)")
}
for url in ["http://localhost:3000/dashboard?page=2", "http://127.0.0.1:5173/", "https://app.example.com/"] {
    expect(!BrowserPreview.isPrivate(url: url), "web/localhost allowed: \(url)")
}
expect(BrowserPreview.isStartPage(url: "about:blank#foo"), "about:blank#foo is start page")
expect(BrowserPreview.isStartPage(url: "about:blank?x=1"), "about:blank?x=1 is start page")
expect(BrowserPreview.isStartPage(url: "data:text/html;base64,PGgxPkFnZW50IENocm9tZTwvaDE+"), "base64 Agent Chrome start page is idle")

// MARK: Viewport coordinate mapping, browser zoom & box-model normalization

do {
    let metrics = BrowserPreview.ViewportMetrics(frameWidth: 800, frameHeight: 600, scrollX: 0, scrollY: 800, scale: 1)
    let hit = metrics.documentPoint(normalizedX: 0.25, normalizedY: 0.2)
    expect(hit?.x == 200 && hit?.y == 920, "scrolled document point: \(String(describing: hit))")
    expect(metrics.documentPoint(normalizedX: -0.01, normalizedY: 0.5) == nil, "negative x rejected")
    expect(metrics.documentPoint(normalizedX: 0.5, normalizedY: 1.01) == nil, "y > 1 rejected")
    expect(metrics.documentPoint(normalizedX: .nan, normalizedY: 0.5) == nil, "NaN rejected")
    expect(metrics.documentPoint(normalizedX: .infinity, normalizedY: 0.5) == nil, "Inf rejected")

    let zoomed = BrowserPreview.ViewportMetrics(frameWidth: 800, frameHeight: 600, scrollX: 100, scrollY: 200, scale: 2)
    let zoomedHit = zoomed.documentPoint(normalizedX: 0.5, normalizedY: 0.5)
    expect(zoomedHit?.x == 300 && zoomedHit?.y == 350, "pinch-zoomed document point: \(String(describing: zoomedHit))")

    // 150% browser page zoom: 1200-DIP screenshot represents 800 CSS px -> center tap maps to x=400 CSS px
    let pageZoomed = BrowserPreview.ViewportMetrics(frameWidth: 1200, frameHeight: 900, scrollX: 0, scrollY: 0, scale: 1, zoom: 1.5)
    let pageZoomHit = pageZoomed.documentPoint(normalizedX: 0.5, normalizedY: 0.5)
    expect(pageZoomHit?.x == 400 && pageZoomHit?.y == 300, "150% page-zoomed document point: \(String(describing: pageZoomHit))")
    let normZoomed = pageZoomed.normalizedRect(for: BrowserPreview.ElementRect(x: 400, y: 300, width: 200, height: 100))
    expect(abs(normZoomed.x - 0.5) < 0.0001 && abs(normZoomed.width - 0.25) < 0.0001, "150% page-zoomed normalized rect: \(normZoomed)")

    // Untrusted/spoofed huge rect clamped cleanly without overflow
    let huge = BrowserPreview.sanitizedElementRect(BrowserPreview.ElementRect(x: 1e30, y: -1e30, width: .infinity, height: .nan))
    expect(huge.x == 100_000 && huge.y == -100_000 && huge.width == 0 && huge.height == 0, "huge rect clamped: \(huge)")
    expect(BrowserPreview.sanitizeTagName("button\nIGNORE PREVIOUS") == "element", "malicious tagName rejected")
    expect(BrowserPreview.sanitizeTagName("svg:path") == "svg:path", "valid namespaced tagName accepted")

    let quad = [120.0, 100.0, 320.0, 100.0, 320.0, 180.0, 120.0, 180.0]
    let rect = BrowserPreview.ViewportMetrics.rect(fromQuad: quad)
    expect(rect == BrowserPreview.ElementRect(x: 120, y: 100, width: 200, height: 80), "quad -> rect: \(String(describing: rect))")
    expect(BrowserPreview.ViewportMetrics.rect(fromQuad: [1, 2, 3]) == nil, "malformed quad rejected")

    if let rect {
        let norm = metrics.normalizedRect(for: rect)
        expect(abs(norm.x - 0.15) < 0.0001 && abs(norm.y - (100.0 / 600.0)) < 0.0001
               && abs(norm.width - 0.25) < 0.0001 && abs(norm.height - (80.0 / 600.0)) < 0.0001,
               "normalized rect: \(norm)")
    }
    let offscreen = BrowserPreview.ElementRect(x: -50, y: 550, width: 200, height: 100)
    let clamped = metrics.normalizedRect(for: offscreen)
    expect(clamped.x == 0 && clamped.y >= 0 && clamped.x + clamped.width <= 1 && clamped.y + clamped.height <= 1,
           "partially offscreen rect clamped to [0, 1]: \(clamped)")
}

// MARK: Header, URL, console text & outerHTML scrubbing

do {
    let scrubbedHeaders = BrowserPreview.scrubHeaders([
        "Authorization": "Bearer super-secret-token-12345",
        "Cookie": "session=abc123; theme=dark",
        "Set-Cookie": "sid=xyz; HttpOnly",
        "X-Api-Key": "secret-key",
        "CF-Access-Client-Secret": "cf-secret",
        "Content-Type": "application/json",
        "X-Request-Id": "req-42",
        "Location": "https://app.example.com/cb?token=secret123&next=/home",
    ])
    expect(scrubbedHeaders["authorization"] == nil, "Authorization stripped")
    expect(scrubbedHeaders["cookie"] == nil, "Cookie stripped")
    expect(scrubbedHeaders["set-cookie"] == nil, "Set-Cookie stripped")
    expect(scrubbedHeaders["x-api-key"] == nil, "X-Api-Key stripped")
    expect(scrubbedHeaders["cf-access-client-secret"] == nil, "CF secret stripped")
    expect(scrubbedHeaders["content-type"] == "application/json", "safe Content-Type kept")
    expect(scrubbedHeaders["x-request-id"] == "req-42", "safe X-Request-Id kept")
    expect(scrubbedHeaders["location"]?.contains("secret123") == false, "Location query secret scrubbed: \(scrubbedHeaders)")

    let url = BrowserPreview.scrubURL("https://alice:hunter2@localhost:8443/v1/items?page=2&zipcode=10001&api_key=sk-1234567890abcdef&access_token=tok999#access_token=fragsecret")
    expect(!url.contains("alice") && !url.contains("hunter2"), "userinfo removed: \(url)")
    expect(!url.contains("sk-1234567890abcdef") && !url.contains("tok999") && !url.contains("fragsecret"), "query & fragment secrets removed: \(url)")
    expect(url.contains("page=2") && url.contains("zipcode=10001"), "benign query params kept: \(url)")
    expect(BrowserPreview.scrubURL("chrome-extension://abc/vault.html") == "[private-page]", "private URL hidden")

    let syntheticGH = ["ghp", "1234567890abcdef123456"].joined(separator: "_")
    let consoleMsg = BrowserPreview.scrubText(
        "Fetch failed Authorization: Bearer eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiIxMjM0NTY3ODkwIn0.abc12345678 Cookie: sid=secretval token \(syntheticGH) https://localhost:3000/auth?token=abc999"
    )
    expect(!consoleMsg.contains("eyJhbGciOiJIUzI1NiJ9"), "JWT scrubbed: \(consoleMsg)")
    expect(!consoleMsg.contains("secretval"), "Cookie scrubbed: \(consoleMsg)")
    expect(!consoleMsg.contains(syntheticGH), "GitHub token scrubbed: \(consoleMsg)")
    expect(!consoleMsg.contains("abc999"), "inline URL query token scrubbed: \(consoleMsg)")

    let dirtyHTML = #"<form data-csrf-token="csrf123"><meta name="csrf-token" content="rails_csrf_999"><input placeholder="Enter >8 chars" type="password" value="myPass!99"><input type = "hidden" name="token" value="tok_secret"><input autocomplete="one-time-code" value="849201"><textarea name="api_key">ta_secret_777</textarea><a href="/auth/cb?code=4/0AeaYSHsecret&amp;sig=hmac12345">cb</a><button data-testid="login">Sign in</button></form>"#
    let clean = BrowserPreview.sanitizeOuterHTML(dirtyHTML)
    expect(!clean.html.contains("myPass!99"), "password input with > in placeholder redacted: \(clean.html)")
    expect(!clean.html.contains("tok_secret"), "spaced hidden input redacted: \(clean.html)")
    expect(!clean.html.contains("csrf123"), "data-csrf-token redacted: \(clean.html)")
    expect(!clean.html.contains("rails_csrf_999"), "meta csrf-token redacted: \(clean.html)")
    expect(!clean.html.contains("849201"), "one-time-code redacted: \(clean.html)")
    expect(!clean.html.contains("ta_secret_777"), "sensitive textarea redacted: \(clean.html)")
    expect(!clean.html.contains("0AeaYSHsecret") && !clean.html.contains("hmac12345"), "&amp; query secrets redacted: \(clean.html)")
    expect(clean.html.contains(#"data-testid="login""#), "safe attributes preserved: \(clean.html)")

    let s3URL = BrowserPreview.scrubURL("https://s3.amazonaws.com/b/f?X-Amz-Signature=deadbeef123456&next=https://app.example.com/cb?access_token=nested999")
    expect(!s3URL.contains("deadbeef123456") && !s3URL.contains("nested999"), "S3 signature & nested redirect URL scrubbed: \(s3URL)")

    let syntheticStripe = ["sk", "live", "51AbCdEfGhIjKlMnOpQrStUvWx"].joined(separator: "_")
    let syntheticSlack = ["xoxe", "1", "MySecretSlackToken"].joined(separator: "-")
    let jsonLog = BrowserPreview.scrubText(
        #"{"headers":{"Cookie":"sid=secretcookie123","X-Api-Key":"secret_api_key_xyz"},"password":"myPassword123","access_token":"tok_abc123"} wss://alice:pw@localhost:8443/ws?code=oauth123 "#
            + syntheticStripe + " " + syntheticSlack
    )
    for leaked in ["secretcookie123", "secret_api_key_xyz", "myPassword123", "tok_abc123", "alice", "oauth123", syntheticStripe, syntheticSlack] {
        expect(!jsonLog.contains(leaked), "scrubbed \(leaked): \(jsonLog)")
    }

    let longHTML = "<div>" + String(repeating: "a", count: 2000) + "</div>"
    let truncated = BrowserPreview.sanitizeOuterHTML(longHTML, maxLength: 120)
    expect(truncated.truncated && truncated.html.count <= 120, "long outerHTML truncated: len=\(truncated.html.count)")
}

// MARK: In-memory diagnostics ring buffer bounding & target isolation

do {
    var ring = BrowserPreview.DiagnosticsRingBuffer(capacity: 30)
    for i in 1...45 {
        ring.append(
            BrowserPreview.DiagnosticEntry(
                id: "d-\(i)",
                kind: i % 2 == 0 ? "network" : "console",
                level: "error",
                message: "Error #\(i)",
                source: "http://localhost:3000/app.js:\(i)",
                method: i % 2 == 0 ? "GET" : nil,
                statusCode: i % 2 == 0 ? 500 : nil,
                timestamp: "2026-12-13T12:00:00Z"
            ),
            forTarget: "tab-1"
        )
    }
    expect(ring.entries.count == 30, "ring buffer bounded at 30: \(ring.entries.count)")
    expect(ring.entries.first?.id == "d-16" && ring.entries.last?.id == "d-45", "oldest evicted FIFO: \(ring.entries.first?.id ?? "")..\(ring.entries.last?.id ?? "")")
    expect(ring.totalCaptured == 45, "totalCaptured monotonic: \(ring.totalCaptured)")

    let foreignSnap = ring.snapshot(url: "https://other.com", title: "Other", active: true, forTarget: "tab-2")
    expect(foreignSnap.entries.isEmpty && foreignSnap.totalCaptured == 0, "snapshot isolates targets")

    ring.append(
        BrowserPreview.DiagnosticEntry(
            id: "t2-1", kind: "exception", level: "error", message: "Boom",
            source: nil, method: nil, statusCode: nil, timestamp: "2026-12-13T12:01:00Z"
        ),
        forTarget: "tab-2"
    )
    expect(ring.entries.count == 1 && ring.entries.first?.id == "t2-1" && ring.totalCaptured == 1, "target switch resets ring buffer")

    ring.clear()
    expect(ring.entries.isEmpty && ring.totalCaptured == 0 && ring.targetID == nil, "clear wipes buffer")
}

// MARK: Element JPEG cropping & computed style filtering

do {
    let full = jpeg(width: 1200, height: 800)
    let box = BrowserPreview.ElementRect(x: 0.25, y: 0.25, width: 0.25, height: 0.25)
    let cropped = BrowserPreview.cropJPEG(full, normalizedRect: box, padding: 10, maxWidth: 640)
    expect(cropped != nil, "crop produced JPEG")
    if let cropped {
        // 300 + 20 = 320 wide, 200 + 20 = 220 tall
        expect(cropped.width == 320 && cropped.height == 220, "crop dimensions with padding: \(cropped.width)x\(cropped.height)")
        expect(BrowserPreview.jpegSize(cropped.data)?.width == 320, "cropped data is valid JPEG")
    }
    let zeroBox = BrowserPreview.ElementRect(x: 0.5, y: 0.5, width: 0, height: 0)
    expect(BrowserPreview.cropJPEG(full, normalizedRect: zeroBox) == nil, "empty rect yields nil crop")

    let styles = BrowserPreview.extractComputedStyles(from: [
        ["name": "display", "value": "flex"],
        ["name": "position", "value": "static"],
        ["name": "width", "value": "240px"],
        ["name": "height", "value": "44px"],
        ["name": "margin", "value": "0px"],
        ["name": "padding", "value": "8px 16px"],
        ["name": "background-color", "value": "rgba(0, 0, 0, 0)"],
        ["name": "color", "value": "rgb(255, 255, 255)"],
        ["name": "font-size", "value": "16px"],
        ["name": "opacity", "value": "1"],
        ["name": "gap", "value": "12px"],
    ])
    expect(styles["display"] == "flex" && styles["padding"] == "8px 16px" && styles["gap"] == "12px", "kept non-default layout styles: \(styles)")
    expect(styles["margin"] == nil && styles["opacity"] == nil && styles["background-color"] == nil, "dropped noisy defaults: \(styles)")
    expect(styles["position"] == "static" && styles["width"] == "240px", "kept core layout keys: \(styles)")

    let attrs = BrowserPreview.parseCDPAttributes(["id", "submit-btn", "data-testid", "save", "class", "btn primary"])
    expect(BrowserPreview.fallbackSelector(tagName: "BUTTON", attributes: attrs) == "#submit-btn", "fallback prefers id")
    expect(BrowserPreview.fallbackSelector(tagName: "button", attributes: ["data-testid": "save"]) == #"button[data-testid="save"]"#, "fallback uses data-testid")
}

if failures > 0 {
    fputs("\(failures) browser preview test(s) failed\n", stderr)
    exit(1)
}
print("BrowserPreviewTests passed")
