import AppKit
import CoreImage
import Foundation
import ImageIO
import UniformTypeIdentifiers
import Vision
import WebKit

/// Bespoke mascot generation (LLM-authored multi-state layered SVG -> 6 crisp RGBA PNG frames)
/// and custom image import (with optional macOS Vision foreground cutout) producing standard
/// `MascotLibrary` sprite packs that hot-load across every Cantrip client and Apple Watch without
/// reinstalling any app.
enum MascotStyle: String, CaseIterable, Codable, Sendable {
    case auto
    case editorial
    case comic
    case anime
    case pixel
    case cyberpunk
    case retro
    case geometric
    case chibi
    case plush
    case minimal

    var guidance: String {
        switch self {
        case .auto:
            return "Choose the single most distinct, authentic art style and color world that fits the user's subject (editorial storybook, bold pop-art comic, 16-bit pixel sprite, stylized anime, graphic emblem, mechanical sci-fi, cozy hand-painted, retro poster, surreal object, etc.) — match the subject's true aesthetic rather than defaulting to cute dark-blue critters."
        case .editorial:
            return "Warm modern editorial / picture-book illustration (think Studio Ghibli meets New Yorker cover): rich textured layering, sunlit or atmospheric color harmony, expressive natural proportions, and crisp graphic storytelling."
        case .comic:
            return "Bold pop-art / Saturday-morning comic illustration with thick tapered ink outlines, punchy cel-shaded shadows, dramatic bright color contrast, and expressive dynamic energy."
        case .anime:
            return "Vibrant stylized anime character/subject with dynamic asymmetrical silhouette, expressive layered hair/costume/prop details, luminous multi-stop eyes with crisp highlights, and clean tapered ink strokes."
        case .pixel:
            return "Strict 16-bit arcade pixel-art sprite built ONLY out of crisp aligned integer-grid `<rect>` pixel blocks (e.g. 16x16px grid cells) with bold retro shading, dithering blocks, and zero smooth curves or blurry gradients."
        case .cyberpunk:
            return "High-contrast futuristic sci-fi / cyberpunk design with angular mechanical plates, glowing holographic accents, bold electric color pops, and intricate technical linework."
        case .retro:
            return "Charming vintage 80s/90s hardware, risograph print, or classic handheld game aesthetic with tactile chunky shapes, warm screen/paper tones, and nostalgic graphic details."
        case .geometric:
            return "Bold Bauhaus / mid-century modern geometric character or emblem built from crisp intersecting circles, arcs, triangles, and striking flat/duotone color planes with iconic clarity."
        case .chibi:
            return "Expressive chibi character with playful proportions, crisp cel-shading gradients, lively props, and bright colorful personality."
        case .plush:
            return "Tactile stitched plush toy or designer vinyl collectible aesthetic with soft radial form shading, sculpted contours, and warm cozy lighting."
        case .minimal:
            return "Ultra-clean contemporary industrial/icon design (Dieter Rams meets Playdate/BMO) using sparse iconic geometry, strong figure-ground contrast, and crisp negative space."
        }
    }

    static func parse(_ raw: String?) -> MascotStyle {
        guard let raw else { return .auto }
        return MascotStyle(rawValue: raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()) ?? .auto
    }
}

// MARK: - Strict SVG Security Sanitizer & Parser

enum MascotSVGSanitizer {
    static let maxSVGBytes = 180_000
    static let stateOrder: [String] = ["idle", "blink", "listening", "thinking", "speaking", "sleeping"]

    struct ParsedDesign: Sendable {
        let title: String?
        let summary: String?
        let sparkX: Double
        let sparkY: Double
        let palette: MascotLibrary.Palette?
        let svg: String
        let presentStates: [String]
    }

    enum SanitizerError: LocalizedError, Equatable {
        case missingSVG
        case tooLarge
        case forbiddenContent(String)

        var errorDescription: String? {
            switch self {
            case .missingSVG: return "Model output did not include a valid `<svg>...</svg>` illustration."
            case .tooLarge: return "Generated SVG exceeded the 180 KB safety limit."
            case .forbiddenContent(let detail): return "Generated SVG contained disallowed content (\(detail))."
            }
        }
    }

    /// Parses either a JSON object `{ title, summary, sparkX, sparkY, palette, svg }` (optionally
    /// inside a markdown fence) or a bare `<svg>...</svg>` response from an LLM.
    static func parseModelOutput(_ rawText: String) throws -> ParsedDesign {
        let trimmed = rawText.trimmingCharacters(in: .whitespacesAndNewlines)

        // 1. Try JSON object extraction first (handles leading/trailing prose or ```json fences)
        if let jsonData = extractJSONObjectData(from: trimmed),
           let obj = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any],
           let rawSVG = obj["svg"] as? String {
            let cleanSVG = try sanitizeSVG(rawSVG)
            let title = (obj["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let summary = (obj["summary"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let sparkX = clampUnit((obj["sparkX"] as? Double) ?? (obj["sparkX"] as? NSNumber)?.doubleValue ?? 0.5)
            let sparkY = clampUnit((obj["sparkY"] as? Double) ?? (obj["sparkY"] as? NSNumber)?.doubleValue ?? 0.28)
            var palette: MascotLibrary.Palette?
            if let palObj = obj["palette"] as? [String: Any],
               let palData = try? JSONSerialization.data(withJSONObject: palObj),
               let decoded = try? JSONDecoder().decode(MascotLibrary.Palette.self, from: palData),
               MascotLibrary.isValidPalette(decoded) {
                palette = decoded
            }
            return ParsedDesign(
                title: (title?.isEmpty == false) ? title : nil,
                summary: (summary?.isEmpty == false) ? summary : nil,
                sparkX: sparkX,
                sparkY: sparkY,
                palette: palette,
                svg: cleanSVG,
                presentStates: detectStates(in: cleanSVG)
            )
        }

        // 2. Fallback: raw `<svg>...</svg>` anywhere in the response
        let cleanSVG = try sanitizeSVG(trimmed)
        return ParsedDesign(
            title: nil,
            summary: nil,
            sparkX: 0.5,
            sparkY: 0.28,
            palette: nil,
            svg: cleanSVG,
            presentStates: detectStates(in: cleanSVG)
        )
    }

    static func sanitizeSVG(_ raw: String) throws -> String {
        guard let startRange = raw.range(of: "<svg", options: [.caseInsensitive]),
              let endRange = raw.range(of: "</svg>", options: [.caseInsensitive, .backwards]),
              startRange.lowerBound < endRange.upperBound else {
            throw SanitizerError.missingSVG
        }
        var svg = String(raw[startRange.lowerBound..<endRange.upperBound])
        guard svg.utf8.count <= maxSVGBytes else { throw SanitizerError.tooLarge }

        // Strip XML comments cleanly
        svg = svg.replacingOccurrences(of: #"<!--[\s\S]*?-->"#, with: "", options: .regularExpression)

        // Reject dangerous executable/embedding tags outright
        let forbiddenTagPatterns: [(String, String)] = [
            (#"<\s*script\b"#, "script tag"),
            (#"<\s*foreignobject\b"#, "foreignObject tag"),
            (#"<\s*iframe\b"#, "iframe tag"),
            (#"<\s*object\b"#, "object tag"),
            (#"<\s*embed\b"#, "embed tag"),
            (#"<\s*link\b"#, "link tag"),
            (#"<\s*meta\b"#, "meta tag"),
            (#"<\s*image\b"#, "external image tag"),
            (#"@import\b"#, "CSS @import"),
            (#"javascript\s*:"#, "javascript: URI"),
            (#"vbscript\s*:"#, "vbscript: URI"),
            (#"data\s*:\s*text/html"#, "data:text/html URI"),
        ]
        for (pattern, label) in forbiddenTagPatterns {
            if svg.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                throw SanitizerError.forbiddenContent(label)
            }
        }

        // Reject external network/file URIs in href / xlink:href / CSS url(...) (internal `#id` refs are fine)
        let externalURIPatterns: [(String, String)] = [
            (#"(?:xlink:)?href\s*=\s*["']\s*(?:https?:|file:|ftp:|//)"#, "external href"),
            (#"url\s*\(\s*["']?\s*(?:https?:|file:|ftp:|//)"#, "external CSS url()"),
        ]
        for (pattern, label) in externalURIPatterns {
            if svg.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                throw SanitizerError.forbiddenContent(label)
            }
        }

        // Strip any inline DOM event handler attributes (onload=, onclick=, etc.)
        svg = svg.replacingOccurrences(
            of: #"\s+on[a-z]+\s*=\s*(?:"[^"]*"|'[^']*'|[^\s>]+)"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )

        // Ensure xmlns is present on root <svg>
        if let openTagEnd = svg.firstIndex(of: ">") {
            let openTag = String(svg[svg.startIndex...openTagEnd])
            if !openTag.lowercased().contains("xmlns=") {
                svg.insert(contentsOf: #" xmlns="http://www.w3.org/2000/svg""#, at: openTagEnd)
            }
        }
        return svg
    }

    static func detectStates(in svg: String) -> [String] {
        var found: [String] = []
        for state in stateOrder {
            let pattern = #"id\s*=\s*["']state-\#(state)["']"#
            if svg.range(of: pattern, options: [.regularExpression, .caseInsensitive]) != nil {
                found.append(state)
            }
        }
        return found
    }

    /// Builds a strict offline-CSP HTML shell that shows ONLY `activeState` among the 6 explicit
    /// `#state-*` expression layers (never matching unrelated groups like `id="state-base"`).
    static func stateHTML(svg: String, activeState: String, width: Int, height: Int) -> String {
        let safeState = stateOrder.contains(activeState) ? activeState : "idle"
        let hiddenSelectors = stateOrder
            .filter { $0 != safeState }
            .map { "#state-\($0)" }
            .joined(separator: ", ")
        return """
        <!doctype html>
        <html>
        <head>
        <meta charset="utf-8">
        <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'; img-src 'none'; script-src 'none';">
        <style>
          html, body {
            margin: 0;
            padding: 0;
            width: \(width)px;
            height: \(height)px;
            background: transparent;
            overflow: hidden;
          }
          svg {
            display: block;
            width: \(width)px;
            height: \(height)px;
          }
          \(hiddenSelectors) { display: none !important; }
          #state-\(safeState) { display: inline !important; }
        </style>
        </head>
        <body>\(svg)</body>
        </html>
        """
    }

    private static func extractJSONObjectData(from text: String) -> Data? {
        // Strip outer markdown fence if present
        var body = text
        if let fenceStart = body.range(of: #"```(?:json)?\s*\n"#, options: .regularExpression),
           let fenceEnd = body.range(of: "\n```", options: .backwards),
           fenceStart.upperBound < fenceEnd.lowerBound {
            body = String(body[fenceStart.upperBound..<fenceEnd.lowerBound])
        }
        guard let firstBrace = body.firstIndex(of: "{"),
              let lastBrace = body.lastIndex(of: "}"),
              firstBrace < lastBrace else { return nil }
        return Data(body[firstBrace...lastBrace].utf8)
    }

    private static func clampUnit(_ value: Double) -> Double {
        guard value.isFinite else { return 0.5 }
        return min(max(value, 0), 1)
    }
}

// MARK: - Native Offscreen WebKit SVG -> Transparent PNG Rasterizer

@MainActor
final class MascotSVGRasterizer {
    nonisolated static let defaultWidth = 512
    nonisolated static let defaultHeight = 640

    enum RasterError: LocalizedError {
        case failed(String)
        case blankImage

        var errorDescription: String? {
            switch self {
            case .failed(let detail): return "Could not rasterize mascot SVG: \(detail)"
            case .blankImage: return "Generated mascot artwork rendered blank."
            }
        }
    }

    private final class NavDelegate: NSObject, WKNavigationDelegate {
        var onFinish: (() -> Void)?
        var onFail: ((Error) -> Void)?

        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
            onFinish?()
        }

        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
            onFail?(error)
        }

        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: Error) {
            onFail?(error)
        }
    }

    /// Rasterizes a sanitized layered SVG into RGBA transparent PNG frames for every present state
    /// (always producing at least `"idle"`). Runs fully offline with JavaScript disabled.
    static func rasterizeStates(
        svg: String,
        states: [String],
        width: Int = defaultWidth,
        height: Int = defaultHeight
    ) async throws -> [String: Data] {
        let targetStates = states.isEmpty ? ["idle"] : (states.contains("idle") ? states : ["idle"] + states)
        let config = WKWebViewConfiguration()
        config.defaultWebpagePreferences.allowsContentJavaScript = false
        let webView = WKWebView(frame: CGRect(x: 0, y: 0, width: width, height: height), configuration: config)
        webView.setValue(false, forKey: "drawsBackground")
        let delegate = NavDelegate()
        webView.navigationDelegate = delegate
        defer {
            webView.navigationDelegate = nil
            delegate.onFinish = nil
            delegate.onFail = nil
        }

        var output: [String: Data] = [:]
        for state in targetStates {
            let html = MascotSVGSanitizer.stateHTML(svg: svg, activeState: state, width: width, height: height)
            var cgImage = try await renderHTML(html, in: webView, delegate: delegate, width: width, height: height, settleMs: 80)
            var normalized = try normalizeRGBAImage(cgImage, width: width, height: height)
            if state == "idle" && !hasVisiblePixels(normalized) {
                // Retry once after extra paint settle for heavier gradients/filters before rejecting
                try? await Task.sleep(for: .milliseconds(220))
                cgImage = try await snapshot(webView: webView, width: width, height: height)
                normalized = try normalizeRGBAImage(cgImage, width: width, height: height)
                guard hasVisiblePixels(normalized) else { throw RasterError.blankImage }
            }
            output[state] = try encodePNG(normalized)
        }
        return output
    }

    private static func renderHTML(
        _ html: String,
        in webView: WKWebView,
        delegate: NavDelegate,
        width: Int,
        height: Int,
        settleMs: Int = 80
    ) async throws -> CGImage {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            var resumed = false
            delegate.onFinish = {
                guard !resumed else { return }
                resumed = true
                continuation.resume()
            }
            delegate.onFail = { error in
                guard !resumed else { return }
                resumed = true
                continuation.resume(throwing: RasterError.failed(error.localizedDescription))
            }
            webView.loadHTMLString(html, baseURL: nil)
        }

        // Allow layout/paint of complex gradients and shapes before taking the snapshot
        try? await Task.sleep(for: .milliseconds(settleMs))
        return try await snapshot(webView: webView, width: width, height: height)
    }

    private static func snapshot(webView: WKWebView, width: Int, height: Int) async throws -> CGImage {
        let snapConfig = WKSnapshotConfiguration()
        snapConfig.rect = CGRect(x: 0, y: 0, width: width, height: height)
        snapConfig.snapshotWidth = NSNumber(value: width)

        let nsImage: NSImage = try await withCheckedThrowingContinuation { continuation in
            webView.takeSnapshot(with: snapConfig) { image, error in
                if let error {
                    continuation.resume(throwing: RasterError.failed(error.localizedDescription))
                } else if let image {
                    continuation.resume(returning: image)
                } else {
                    continuation.resume(throwing: RasterError.failed("Empty snapshot image."))
                }
            }
        }
        var rect = CGRect(x: 0, y: 0, width: width, height: height)
        guard let cg = nsImage.cgImage(forProposedRect: &rect, context: nil, hints: nil) else {
            throw RasterError.failed("Could not extract CGImage from snapshot.")
        }
        return cg
    }

    nonisolated static func normalizeRGBAImage(_ source: CGImage, width: Int, height: Int) throws -> CGImage {
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil,
            width: width,
            height: height,
            bitsPerComponent: 8,
            bytesPerRow: width * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw RasterError.failed("Could not create RGBA context.")
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high
        ctx.draw(source, in: CGRect(x: 0, y: 0, width: width, height: height))
        guard let result = ctx.makeImage() else {
            throw RasterError.failed("Could not finalize normalized image.")
        }
        return result
    }

    nonisolated static func encodePNG(_ image: CGImage) throws -> Data {
        let out = NSMutableData()
        guard let dest = CGImageDestinationCreateWithData(out, UTType.png.identifier as CFString, 1, nil) else {
            throw RasterError.failed("Could not create PNG encoder.")
        }
        CGImageDestinationAddImage(dest, image, nil)
        guard CGImageDestinationFinalize(dest) else {
            throw RasterError.failed("Could not write PNG bytes.")
        }
        return out as Data
    }

    nonisolated static func hasVisiblePixels(_ image: CGImage) -> Bool {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return false }
        let cs = CGColorSpaceCreateDeviceRGB()
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        guard let ctx = CGContext(
            data: &pixels,
            width: w,
            height: h,
            bitsPerComponent: 8,
            bytesPerRow: w * 4,
            space: cs,
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
        var opaqueCount = 0
        let step = max(1, (w * h) / 4096)
        var idx = 0
        while idx < w * h {
            if pixels[idx * 4 + 3] > 24 { opaqueCount += 1 }
            idx += step
        }
        return opaqueCount >= 16
    }
}

// MARK: - Custom Image Importer (PNG/JPEG/HEIC/WebP + macOS Vision Background Removal)

enum MascotImageImporter {
    static let maxUploadBytes = 10_000_000
    static let canvasWidth = 512
    static let canvasHeight = 640

    struct ImportedImage: Sendable {
        let pngData: Data
        let removedBackground: Bool
        let extractedPalette: MascotLibrary.Palette
    }

    enum ImportError: LocalizedError {
        case invalidImage
        case tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidImage: return "Could not decode uploaded image. Use PNG, JPEG, HEIC, or WebP."
            case .tooLarge: return "Uploaded mascot image must be 10 MB or smaller."
            }
        }
    }

    /// Decodes an arbitrary image, optionally runs macOS Vision foreground cutout onto transparency,
    /// frames it cleanly inside a 512×640 Watch + Cantrip avatar canvas, and derives a matching accent palette.
    static func process(data: Data, removeBackground: Bool = true) throws -> ImportedImage {
        guard !data.isEmpty else { throw ImportError.invalidImage }
        guard data.count <= maxUploadBytes else { throw ImportError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let rawImage = CGImageSourceCreateImageAtIndex(source, 0, nil) else {
            throw ImportError.invalidImage
        }

        // Apply EXIF orientation if present via CIImage
        let oriented = applyOrientation(to: rawImage, source: source) ?? rawImage

        var working = oriented
        var didRemoveBG = false
        if removeBackground, !alreadyHasSignificantTransparency(oriented) {
            if let cutout = tryVisionForegroundCutout(oriented) {
                working = cutout
                didRemoveBG = true
            }
        }

        let framed = try frameForMascotCanvas(working, width: canvasWidth, height: canvasHeight, padTransparent: didRemoveBG || alreadyHasSignificantTransparency(working))
        let palette = extractPalette(from: framed)
        let png = try MascotSVGRasterizer.encodePNG(framed)
        return ImportedImage(pngData: png, removedBackground: didRemoveBG, extractedPalette: palette)
    }

    private static func applyOrientation(to image: CGImage, source: CGImageSource) -> CGImage? {
        guard let props = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let orientation = props[kCGImagePropertyOrientation] as? Int32,
              orientation != 1 else {
            return image
        }
        let ci = CIImage(cgImage: image).oriented(forExifOrientation: orientation)
        return CIContext(options: nil).createCGImage(ci, from: ci.extent)
    }

    private static func alreadyHasSignificantTransparency(_ image: CGImage) -> Bool {
        let info = image.alphaInfo
        guard info != .none && info != .noneSkipLast && info != .noneSkipFirst else { return false }
        let w = min(image.width, 128), h = min(image.height, 128)
        guard let small = try? MascotSVGRasterizer.normalizeRGBAImage(image, width: w, height: h) else { return false }
        var pixels = [UInt8](repeating: 0, count: w * h * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return false }
        ctx.draw(small, in: CGRect(x: 0, y: 0, width: w, height: h))
        // Check corners + border for transparency
        var transparentBorder = 0
        var totalBorder = 0
        for x in 0..<w {
            for y in [0, h - 1] {
                totalBorder += 1
                if pixels[(y * w + x) * 4 + 3] < 40 { transparentBorder += 1 }
            }
        }
        return totalBorder > 0 && Double(transparentBorder) / Double(totalBorder) > 0.35
    }

    private static func tryVisionForegroundCutout(_ image: CGImage) -> CGImage? {
        guard #available(macOS 14.0, *) else { return nil }
        let request = VNGenerateForegroundInstanceMaskRequest()
        let handler = VNImageRequestHandler(cgImage: image, options: [:])
        do {
            try handler.perform([request])
            guard let observation = request.results?.first,
                  !observation.allInstances.isEmpty else { return nil }
            let maskBuffer = try observation.generateScaledMaskForImage(forInstances: observation.allInstances, from: handler)
            let inputCI = CIImage(cgImage: image)
            let maskCI = CIImage(cvPixelBuffer: maskBuffer)
            let clearBG = CIImage(color: CIColor(red: 0, green: 0, blue: 0, alpha: 0)).cropped(to: inputCI.extent)
            guard let blend = CIFilter(name: "CIBlendWithMask") else { return nil }
            blend.setValue(inputCI, forKey: kCIInputImageKey)
            blend.setValue(clearBG, forKey: kCIInputBackgroundImageKey)
            blend.setValue(maskCI, forKey: kCIInputMaskImageKey)
            guard let outCI = blend.outputImage,
                  let outCG = CIContext(options: nil).createCGImage(outCI, from: inputCI.extent),
                  MascotSVGRasterizer.hasVisiblePixels(outCG) else { return nil }
            return outCG
        } catch {
            Log.write("mascot-import: Vision background cutout skipped: \(error.localizedDescription)")
            return nil
        }
    }

    private static func frameForMascotCanvas(_ image: CGImage, width: Int, height: Int, padTransparent: Bool) throws -> CGImage {
        let cropped: CGImage
        if padTransparent, let bbox = nonTransparentBoundingBox(of: image), bbox.width >= 16, bbox.height >= 16 {
            cropped = image.cropping(to: bbox) ?? image
        } else {
            cropped = image
        }

        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else {
            throw ImportError.invalidImage
        }
        ctx.clear(CGRect(x: 0, y: 0, width: width, height: height))
        ctx.interpolationQuality = .high

        let iw = CGFloat(cropped.width), ih = CGFloat(cropped.height)
        let cw = CGFloat(width), ch = CGFloat(height)
        if padTransparent {
            // Leave headroom at top for Watch clock and comfortable padding around transparent cutout
            let availW = cw * 0.88
            let availH = ch * 0.82
            let scale = min(availW / iw, availH / ih)
            let dw = iw * scale, dh = ih * scale
            // CoreGraphics origin is bottom-left; nudge slightly below center so Watch clock clears top
            let dx = (cw - dw) * 0.5
            let dy = (ch - dh) * 0.44
            ctx.draw(cropped, in: CGRect(x: dx, y: dy, width: dw, height: dh))
        } else {
            // Opaque full artwork: aspect-fill center crop cleanly into 512×640
            let scale = max(cw / iw, ch / ih)
            let dw = iw * scale, dh = ih * scale
            let dx = (cw - dw) * 0.5
            let dy = (ch - dh) * 0.5
            ctx.draw(cropped, in: CGRect(x: dx, y: dy, width: dw, height: dh))
        }
        guard let result = ctx.makeImage() else { throw ImportError.invalidImage }
        return result
    }

    private static func nonTransparentBoundingBox(of image: CGImage) -> CGRect? {
        let w = image.width, h = image.height
        guard w > 0, h > 0 else { return nil }
        let sampleW = min(w, 256), sampleH = min(h, 256)
        guard let small = try? MascotSVGRasterizer.normalizeRGBAImage(image, width: sampleW, height: sampleH) else { return nil }
        var pixels = [UInt8](repeating: 0, count: sampleW * sampleH * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels, width: sampleW, height: sampleH, bitsPerComponent: 8, bytesPerRow: sampleW * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return nil }
        ctx.draw(small, in: CGRect(x: 0, y: 0, width: sampleW, height: sampleH))

        var minX = sampleW, minY = sampleH, maxX = -1, maxY = -1
        for y in 0..<sampleH {
            for x in 0..<sampleW {
                if pixels[(y * sampleW + x) * 4 + 3] > 28 {
                    if x < minX { minX = x }
                    if x > maxX { maxX = x }
                    if y < minY { minY = y }
                    if y > maxY { maxY = y }
                }
            }
        }
        guard maxX >= minX, maxY >= minY else { return nil }
        let sx = CGFloat(w) / CGFloat(sampleW)
        let sy = CGFloat(h) / CGFloat(sampleH)
        return CGRect(
            x: floor(CGFloat(minX) * sx),
            y: floor(CGFloat(minY) * sy),
            width: ceil(CGFloat(maxX - minX + 1) * sx),
            height: ceil(CGFloat(maxY - minY + 1) * sy)
        )
    }

    static func extractPalette(from image: CGImage) -> MascotLibrary.Palette {
        let sw = 48, sh = 60
        guard let small = try? MascotSVGRasterizer.normalizeRGBAImage(image, width: sw, height: sh) else {
            return .luma
        }
        var pixels = [UInt8](repeating: 0, count: sw * sh * 4)
        let cs = CGColorSpaceCreateDeviceRGB()
        guard let ctx = CGContext(
            data: &pixels, width: sw, height: sh, bitsPerComponent: 8, bytesPerRow: sw * 4,
            space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
        ) else { return .luma }
        ctx.draw(small, in: CGRect(x: 0, y: 0, width: sw, height: sh))

        var bestSat: Double = -1
        var accentRGB: (Int, Int, Int) = (92, 232, 220)
        var rSum = 0.0, gSum = 0.0, bSum = 0.0, count = 0.0
        for i in 0..<(sw * sh) {
            let a = Double(pixels[i * 4 + 3]) / 255.0
            guard a > 0.5 else { continue }
            let r = min(255.0, Double(pixels[i * 4]) / a)
            let g = min(255.0, Double(pixels[i * 4 + 1]) / a)
            let b = min(255.0, Double(pixels[i * 4 + 2]) / a)
            rSum += r; gSum += g; bSum += b; count += 1
            let maxC = max(r, g, b), minC = min(r, g, b)
            let sat = maxC > 25 ? (maxC - minC) / maxC : 0
            let score = sat * (maxC / 255.0)
            if score > bestSat, maxC > 75 {
                bestSat = score
                accentRGB = (Int(r), Int(g), Int(b))
            }
        }
        guard count > 10 else { return .luma }
        let avgR = Int(rSum / count), avgG = Int(gSum / count), avgB = Int(bSum / count)
        let bgR = max(12, Int(Double(accentRGB.0) * 0.22))
        let bgG = max(14, Int(Double(accentRGB.1) * 0.22))
        let bgB = max(24, Int(Double(accentRGB.2) * 0.28))
        return MascotLibrary.Palette(
            bgTop: hex(bgR, bgG, bgB),
            bgBottom: "#000000",
            primary: hex(min(255, avgR + 40), min(255, avgG + 40), min(255, avgB + 40)),
            secondary: hex(avgR, avgG, avgB),
            accent: hex(accentRGB.0, accentRGB.1, accentRGB.2),
            eye: hex(accentRGB.0, accentRGB.1, accentRGB.2),
            cheek: "#FF7EB3",
            ink: "#141022"
        )
    }

    private static func hex(_ r: Int, _ g: Int, _ b: Int) -> String {
        String(format: "#%02X%02X%02X", min(max(r, 0), 255), min(max(g, 0), 255), min(max(b, 0), 255))
    }
}

// MARK: - Unified Flexible Mascot Generator

final class MascotGenerator: @unchecked Sendable {
    static let shared = MascotGenerator()

    struct GenerationResult: Sendable {
        let pack: MascotLibrary.PackSummary
        /// `"llm-svg"` | `"vector-fallback"`
        let generator: String
        let model: String?
        let fallbackReason: String?
    }

    struct ImportResult: Sendable {
        let pack: MascotLibrary.PackSummary
        let removedBackground: Bool
    }

    typealias OneShotRunnerFactory = @Sendable (OneShotConfiguration) -> any OneShotRunning
    typealias SVGRasterizeClosure = @MainActor (_ svg: String, _ states: [String]) async throws -> [String: Data]

    var oneShotRunnerFactory: OneShotRunnerFactory = { OneShotCompletion(configuration: $0) }
    var svgRasterizer: SVGRasterizeClosure = { svg, states in
        try await MascotSVGRasterizer.rasterizeStates(svg: svg, states: states)
    }

    static func buildDesignPrompt(prompt: String, style: MascotStyle) -> OneShotPrompt {
        let system = """
        You are an elite, versatile illustrator and character/icon designer creating bespoke animated SVG artwork for Apple Watch and mobile/desktop circular avatars.

        Total creative freedom:
        - Honor the user's exact concept, theme, mood, and world — whether it is a creature, person, robot/mecha, food, everyday object (ramen bowl, vintage Mac, cassette tape, lava lamp, bonsai, potion, spacecraft), mythical being, pop-art badge, or abstract geometric entity.
        - Vary silhouettes, proportions, angles, poses, and visual motifs organically to match the subject. Avoid repetitive symmetrical upright pill-body templates.
        - Choose a rich, authentic color palette (`palette.bgTop`, `palette.bgBottom`, `primary`, `secondary`, `accent`, `eye`, `cheek`, `ink`) that fits the subject's world — warm sunset amber, lush emerald, sunlit cream/terracotta, vibrant pop-art coral/yellow, crisp editorial ivory, retro sage/ochre, volcanic crimson, deep ocean teal, synthwave magenta, or monochrome ink. Do NOT default to dark blue-purple unless the prompt asks for night/space/indigo!
        - Invent an original, evocative `title` tailored to the concept (never recycle generic house names).

        Art direction: \(style.guidance)

        Strict technical requirements:
        1. Return ONLY a single valid JSON object (no markdown fences, no commentary outside JSON):
           {
             "title": "Short 2-3 word original title",
             "summary": "1-sentence description (<=100 chars)",
             "sparkX": 0.5,
             "sparkY": 0.25,
             "palette": {
               "bgTop": "<hex matching the theme's backdrop top>",
               "bgBottom": "<hex matching the theme's backdrop edge/bottom>",
               "primary": "<hex>",
               "secondary": "<hex>",
               "accent": "<hex>",
               "eye": "<hex>",
               "cheek": "<hex>",
               "ink": "<hex>"
             },
             "svg": "<svg xmlns=\\"http://www.w3.org/2000/svg\\" viewBox=\\"0 0 512 640\\">...</svg>"
           }
        2. SVG canvas & framing:
           - Exact `viewBox="0 0 512 640"` with a TRANSPARENT background (never draw a full-bleed opaque rectangle covering `512x640`; the host apps composite your transparent artwork over your chosen `palette.bgTop` -> `palette.bgBottom` theme backdrop, or pure black in Watch Always-On mode).
           - Frame the subject generously inside `x: 56..456, y: 92..548` with the primary focal face/center around `x: 90..422, y: 120..470` so both tall Watch displays and circular avatars crop cleanly while keeping subtle top headroom (`y < 76`) for the Watch clock.
           - High visual craft: use `<defs>` gradients, expressive silhouettes, layered highlights/shadows, props, textures, and bold contrast so the artwork reads clearly at both 44px and full screen.
        3. EXACTLY 6 animated expression/state layers sharing one base illustration:
           - Put all shared anatomy, costume, props, and details in `<g id="layer-base">...</g>` (always visible; do NOT give the base group an `id` starting with `state-`).
           - Put ONLY the state-specific eyes, mouth, screen readout, flame/aura, or micro-accents inside these 6 sibling groups directly inside `<svg>`:
             * `<g id="state-idle">` — signature resting expression
             * `<g id="state-blink">` — naturally closed blink or soft pulse
             * `<g id="state-listening">` — attentive/alert expression + subtle listening cue
             * `<g id="state-thinking">` — thoughtful gaze or processing indicator/sparkle
             * `<g id="state-speaking">` — animated expressive talking/active state
             * `<g id="state-sleeping">` — calm resting/powered-down state + subtle sleep cue
        4. Pure static SVG only: NO `<script>`, NO `<foreignObject>`, NO `<image>`, NO event handlers (`on*`), NO external `http`/`https` URLs (internal `url(#...)` defs are great). Keep total SVG clean and self-contained (~6–28 KB).
        """
        let user = "Create an original 6-state layered SVG artwork for: \(prompt)"
        return OneShotPrompt(system: system, turns: [.init(role: "user", text: user)], maxTokens: 8192)
    }

    /// Generates a brand-new bespoke mascot pack using Cantrip's configured LLM chain (`mode == "ai"`, default)
    /// and native macOS SVG rasterization into a 6-state transparent PNG sprite pack. Automatically fails over
    /// across configured backends/models if one produces malformed or blank SVG, and falls back cleanly to
    /// the instant parametric vector generator only when `mode == "instant"` or every LLM target fails.
    func generate(
        prompt: String,
        title: String? = nil,
        id: String? = nil,
        style: MascotStyle = .auto,
        mode: String = "ai",
        activate: Bool = true,
        library: MascotLibrary = .shared
    ) async throws -> GenerationResult {
        let cleanedPrompt = prompt.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanedPrompt.isEmpty else {
            throw MascotLibrary.Failure.invalidManifest("Describe the mascot you want to generate.")
        }

        let normalizedMode = mode.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if normalizedMode == "instant" || normalizedMode == "vector" {
            let pack = try library.generatePack(prompt: cleanedPrompt, title: title, id: id, activate: activate)
            return GenerationResult(pack: pack, generator: "vector-fallback", model: nil, fallbackReason: nil)
        }

        do {
            let (parsed, frames, modelLabel) = try await runBespokeLLMDesignAndRasterize(prompt: cleanedPrompt, style: style)

            let existingIDs = Set(library.catalog().packs.map(\.id))
            let resolvedTitle = nonEmpty(title)
                ?? nonEmpty(parsed.title)
                ?? deriveTitle(from: cleanedPrompt)
            let resolvedSummary = nonEmpty(parsed.summary)
                ?? String(cleanedPrompt.prefix(120))
            let uniqueID = uniqueCustomID(preferred: id ?? resolvedTitle, existingIDs: existingIDs)

            let manifest = MascotLibrary.PackManifest(
                version: 2,
                id: uniqueID,
                title: String(resolvedTitle.prefix(40)),
                summary: String(resolvedSummary.prefix(140)),
                kind: "sprite",
                aspectMode: "fullscreen",
                sparkX: parsed.sparkX,
                sparkY: parsed.sparkY,
                palette: parsed.palette ?? .luma,
                vectorSpec: nil,
                frames: nil,
                prompt: cleanedPrompt,
                createdAt: Date().timeIntervalSince1970
            )
            let installed = try library.installPack(
                manifest: manifest,
                frames: frames,
                sourceSVG: parsed.svg,
                activate: activate
            )
            Log.write("mascot-generator: created bespoke LLM SVG sprite '\(installed.id)' (\(installed.title), \(frames.count) states) via \(modelLabel)")
            return GenerationResult(pack: installed, generator: "llm-svg", model: modelLabel, fallbackReason: nil)
        } catch {
            let reason = (error as? OneShotError)?.message ?? error.localizedDescription
            Log.write("mascot-generator: bespoke LLM generation fell back to instant vector (\(reason))")
            let fallback = try library.generatePack(prompt: cleanedPrompt, title: title, id: id, activate: activate)
            return GenerationResult(pack: fallback, generator: "vector-fallback", model: nil, fallbackReason: reason)
        }
    }

    /// Imports an uploaded PNG/JPEG/HEIC/WebP image (plus optional extra state frames) into a
    /// host-served `MascotLibrary` sprite pack with optional Vision background cutout.
    func importImage(
        imageData: Data,
        title: String,
        id: String? = nil,
        removeBackground: Bool = true,
        extraFrames: [String: Data] = [:],
        activate: Bool = true,
        library: MascotLibrary = .shared
    ) throws -> ImportResult {
        let cleanedTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let resolvedTitle = cleanedTitle.isEmpty ? "Custom Mascot" : String(cleanedTitle.prefix(40))
        let primary = try MascotImageImporter.process(data: imageData, removeBackground: removeBackground)

        var frames: [String: Data] = ["idle": primary.pngData]
        for state in MascotLibrary.validFrameStates where state != "idle" {
            if let raw = extraFrames[state], !raw.isEmpty {
                let processed = try MascotImageImporter.process(data: raw, removeBackground: removeBackground)
                frames[state] = processed.pngData
            }
        }

        let existingIDs = Set(library.catalog().packs.map(\.id))
        let uniqueID = uniqueCustomID(preferred: id ?? resolvedTitle, existingIDs: existingIDs)
        let manifest = MascotLibrary.PackManifest(
            version: 2,
            id: uniqueID,
            title: resolvedTitle,
            summary: primary.removedBackground ? "Imported custom mascot (cutout)" : "Imported custom mascot",
            kind: "sprite",
            aspectMode: "fullscreen",
            sparkX: 0.5,
            sparkY: 0.24,
            palette: primary.extractedPalette,
            vectorSpec: nil,
            frames: nil,
            prompt: nil,
            createdAt: Date().timeIntervalSince1970
        )
        let installed = try library.installPack(manifest: manifest, frames: frames, activate: activate)
        Log.write("mascot-generator: imported custom mascot '\(installed.id)' (\(installed.title), cutout=\(primary.removedBackground), states=\(frames.count))")
        return ImportResult(pack: installed, removedBackground: primary.removedBackground)
    }

    // MARK: - Private LLM Execution

    private func runBespokeLLMDesignAndRasterize(
        prompt: String,
        style: MascotStyle
    ) async throws -> (MascotSVGSanitizer.ParsedDesign, [String: Data], String) {
        let (config, targets): (OneShotConfiguration, [OneShotTarget]) = await MainActor.run {
            let settings = AppSettings.shared
            let cfg = OneShotConfiguration.current(settings)
            // Prefer the user's primary configured high-craft models (e.g. gemini-4-neon, Claude opus/sonnet)
            // first, then deduplicated standard-tier backups so a malformed/blank SVG from one model fails
            // over to the next illustrator cleanly instead of dropping to parametric vector fallback.
            let combined = settings.openAIEndpointChain() + settings.openAIEndpointChain(tier: .standard)
            var seen = Set<String>()
            let expanded = combined.flatMap { settings.expandedTargets($0) }
                .filter { OneShotCompletion.unsupportedReason($0.backend) == nil }
                .compactMap { target -> OneShotTarget? in
                    var tuned = target
                    if tuned.effort.isEmpty || tuned.effort == "xhigh" || tuned.effort == "max" || tuned.effort == "high" {
                        tuned.effort = "low"
                    }
                    let key = "\(tuned.backend.rawValue)::\(tuned.model)"
                    guard seen.insert(key).inserted else { return nil }
                    return tuned
                }
            return (cfg, expanded)
        }
        guard !targets.isEmpty else {
            throw OneShotError.unavailable("No supported Cantrip backend is configured for one-shot mascot generation.")
        }

        let runner = oneShotRunnerFactory(config)
        let oneShotPrompt = Self.buildDesignPrompt(prompt: prompt, style: style)
        var lastError: Error = OneShotError.failed("Mascot generation failed.")

        for target in targets {
            let isLimited = await MainActor.run {
                BackendLimitTracker.shared.usageLimitedUntil(target.backend, model: target.model) != nil
            }
            if isLimited { continue }
            do {
                let result = try await runner.run(oneShotPrompt, on: target, timeout: 85)
                let parsed = try MascotSVGSanitizer.parseModelOutput(result.text)
                let frames = try await svgRasterizer(parsed.svg, parsed.presentStates)
                guard frames["idle"] != nil else {
                    throw MascotSVGRasterizer.RasterError.blankImage
                }
                return (parsed, frames, target.label)
            } catch let err as OneShotError {
                lastError = err
                Log.write("mascot-generator: target '\(target.label)' failed: \(err.message)")
                if case .usageLimit(let report, _) = err {
                    await MainActor.run {
                        BackendLimitTracker.shared.markLimited(
                            target.backend, model: target.model, message: report.code, report: report
                        )
                    }
                }
                continue
            } catch {
                lastError = error
                Log.write("mascot-generator: target '\(target.label)' output rejected (\(error.localizedDescription)); trying next model")
                continue
            }
        }
        throw lastError
    }

    private func nonEmpty(_ raw: String?) -> String? {
        guard let trimmed = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !trimmed.isEmpty else { return nil }
        return trimmed
    }

    private func deriveTitle(from prompt: String) -> String {
        let stopWords: Set<String> = [
            "a", "an", "the", "with", "and", "in", "of", "for", "that", "make", "create", "generate", "new", "mascot", "cute",
        ]
        let words = prompt
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty && !stopWords.contains($0.lowercased()) }
            .prefix(3)
            .map { $0.prefix(1).uppercased() + $0.dropFirst().lowercased() }
        return words.isEmpty ? "Custom Mascot" : words.joined(separator: " ")
    }

    private func uniqueCustomID(preferred: String, existingIDs: Set<String>) -> String {
        let base = MascotLibrary.slugify(preferred, fallback: "custom-mascot")
        var candidate = base
        var suffix = 2
        while existingIDs.contains(candidate) || MascotLibrary.reservedIDs.contains(candidate) {
            candidate = "\(String(base.prefix(40)))-\(suffix)"
            suffix += 1
        }
        return candidate
    }
}
