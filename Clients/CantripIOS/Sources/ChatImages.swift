import ImageIO
import MarkdownUI
import SwiftUI
#if canImport(UIKit)
import UIKit
#endif

enum ChatImageDecoder {
    static func decode(_ data: Data, maximumDimension: Int,
                       maximumBytes: Int = ImageAttachmentProcessor.maximumImageBytes) throws -> UIImage {
        guard !data.isEmpty, data.count <= maximumBytes,
              let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { throw ImageAttachmentError.invalidImage }
        return UIImage(cgImage: image)
    }

    @MainActor
    static func load(
        _ source: ChatMessageImage, remote: CantripRemoteModel, thumbnail: Bool
    ) async throws -> UIImage {
        let identity = remote.usageIdentity
        let data: Data
        if let local = source.data {
            data = local
        } else if let sessionID = source.sessionID {
            return try await remote.image(
                sessionID: sessionID, imageID: source.id, thumbnail: thumbnail
            )
        } else {
            throw ImageAttachmentError.invalidImage
        }
        let image = try await Task.detached(priority: .userInitiated) {
            try decode(data, maximumDimension: thumbnail ? 320 : ImageAttachmentProcessor.maximumDimension)
        }.value
        try Task.checkCancellation()
        guard identity == remote.usageIdentity else { throw CancellationError() }
        return image
    }
}

/// Markdown links to a Mac image open the full-size viewer instead of a dead file link.
enum ChatPreviewLink {
    enum Action: Equatable {
        case preview(ChatMessageImage)
        case discard
        case inherited
    }

    static func action(for url: URL, images: [ChatMessageImage]) -> Action {
        if let source = ChatMessageImage.preview(for: url, images: images) { return .preview(source) }
        // Unknown preview IDs and Mac file paths from older hosts cannot open on this device.
        return url.scheme == "cantrip-preview" || url.isFileURL ? .discard : .inherited
    }
}

/// A Mac preview in a compact row, with the label it sat under.
struct ChatPreviewTile: Identifiable, Equatable {
    let image: ChatMessageImage
    let caption: String
    var id: String { image.id }
}

/// Markdown images on their own lines, outside code fences.
enum ChatMarkdownImages {
    private static let imageLine = try! NSRegularExpression(
        pattern: #"^ {0,3}!\[[^\]\r\n]*\]\((<[^>\r\n]+>|[^()\r\n]+)\)[ \t]*\r?$"#
    )

    /// What shows instead of an image line that isn't loaded (as on Windows and the browser).
    static func unloadedLabel(_ line: String) -> String {
        let ns = line as NSString
        guard let match = imageLine.firstMatch(in: line, range: NSRange(location: 0, length: ns.length)) else {
            return "Image not loaded"
        }
        let whole = ns.substring(with: match.range)
        let alt = whole.firstIndex(of: "[").flatMap { open in
            whole[whole.index(after: open)...].firstIndex(of: "]").map { String(whole[whole.index(after: open)..<$0]) }
        }?.trimmingCharacters(in: .whitespaces) ?? ""
        let target = ns.substring(with: match.range(at: 1)).trimmingCharacters(in: CharacterSet(charactersIn: "<>"))
        let web = target.lowercased().hasPrefix("https://") || target.lowercased().hasPrefix("http://")
        let label = web ? "Image not loaded" : "Image on the Mac"
        return alt.isEmpty ? label : "\(label): \(alt)"
    }

    /// "**Before**\n![..](..)" is one paragraph, and MarkdownUI draws nothing for an image
    /// inside text. A blank line between an image line and adjacent text makes it a block.
    static func separatingBlocks(_ text: String) -> String {
        guard text.contains("![") else { return text }
        let lines = text.components(separatedBy: "\n")
        let images = imageLineIndices(lines)
        guard !images.isEmpty else { return text }
        var output: [String] = []
        output.reserveCapacity(lines.count + images.count * 2)
        for (index, line) in lines.enumerated() {
            if index > 0, images.contains(index) != images.contains(index - 1),
               !isBlank(line), !isBlank(lines[index - 1]) {
                output.append("")
            }
            output.append(line)
        }
        return output.joined(separator: "\n")
    }

    /// Takes standalone Mac previews out of `text`, in order, so a compact row can show them.
    /// A bold or heading label right above an image ("**Light — before**") becomes its caption.
    static func extractingPreviews(
        _ text: String, images: [ChatMessageImage]
    ) -> (text: String, previews: [ChatPreviewTile]) {
        guard !images.isEmpty, text.contains("![") else { return (text, []) }
        let lines = text.components(separatedBy: "\n")
        var previews: [ChatPreviewTile] = []
        var removed = Set<Int>()
        for index in imageLineIndices(lines).sorted() {
            let line = lines[index] as NSString
            guard let match = imageLine.firstMatch(in: lines[index], range: NSRange(location: 0, length: line.length)),
                  let source = ChatMessageImage.preview(
                    for: URL(string: line.substring(with: match.range(at: 1))), images: images
                  ) else { continue }
            removed.insert(index)
            var caption = source.altText?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            var above = index - 1
            while above >= 0, isBlank(lines[above]) { above -= 1 }
            if above >= 0, !removed.contains(above), let label = label(lines[above]) {
                removed.insert(above)
                caption = label
            }
            if !previews.contains(where: { $0.image.id == source.id }) {
                previews.append(.init(image: source, caption: caption.isEmpty ? "Image" : caption))
            }
        }
        let kept = lines.enumerated().filter { !removed.contains($0.offset) }.map(\.element)
        return (kept.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines), previews)
    }

    private static let labelLine = try! NSRegularExpression(
        pattern: #"^ {0,3}(?:#{1,6}[ \t]+(.+?)[ \t]*#*|\*\*([^*]+)\*\*|__([^_]+)__)[ \t]*\r?$"#
    )

    /// The text of a line that is only a bold phrase or a heading.
    private static func label(_ line: String) -> String? {
        let string = line as NSString
        guard let match = labelLine.firstMatch(in: line, range: NSRange(location: 0, length: string.length)) else {
            return nil
        }
        for group in 1...3 where match.range(at: group).location != NSNotFound {
            var text = string.substring(with: match.range(at: group)).trimmingCharacters(in: .whitespaces)
            if text.hasSuffix(":") { text.removeLast() }
            return text.isEmpty ? nil : text
        }
        return nil
    }

    private static func imageLineIndices(_ lines: [String]) -> Set<Int> {
        var fence: (Character, Int)?
        var indices = Set<Int>()
        for (index, line) in lines.enumerated() {
            let trimmed = line.trimmingCharacters(in: .whitespaces)
            if let active = fence {
                if trimmed.prefix(while: { $0 == active.0 }).count >= active.1,
                   trimmed.allSatisfy({ $0 == active.0 || $0.isWhitespace }) { fence = nil }
                continue
            }
            if let first = trimmed.first, first == "`" || first == "~" {
                let count = trimmed.prefix(while: { $0 == first }).count
                if count >= 3 { fence = (first, count); continue }
            }
            guard line.contains("![") else { continue }
            let range = NSRange(location: 0, length: (line as NSString).length)
            if imageLine.firstMatch(in: line, range: range) != nil { indices.insert(index) }
        }
        return indices
    }

    private static func isBlank(_ line: String) -> Bool { line.allSatisfy(\.isWhitespace) }
}

/// A reply's markdown. Prose between code fences, tables and images is one selectable text view,
/// so a selection runs across paragraphs, lists and headings (`CantripRichText`); tables are grids.
struct ChatAssistantText: View {
    let text: String
    let images: [ChatMessageImage]
    /// Not observed: a reply's text redraws when it changes, not on every poll of the Mac.
    let remote: CantripRemoteModel
    var messageID: String? = nil
    var size: CantripRichText.Size = .body
    /// Progress notes: secondary color.
    var secondary = false
    /// False shows each image's description instead of loading it (Private Local loads nothing).
    var loadsImages = true
    var streaming = false
    /// Checkpoints earlier in the same reply (`ReplyCheckpoints`).
    var checkpointsBefore = 0
    @Environment(\.openURL) private var openURL
    @Environment(\.cantripMentionLinks) private var mentionLinks
    @Environment(\.cantripProseMaxWidth) private var proseMaxWidth

    var body: some View {
        ReplyCheckpointStack(text: text, streaming: streaming, after: checkpointsBefore,
                             spacing: size == .body ? 12 : 8) { part, isLast in
            content(part, streaming: streaming && isLast)
        }
    }

    @ViewBuilder
    private func content(_ text: String, streaming: Bool) -> some View {
        // Hide fenced protocol/card JSON blocks mid-stream and on any unfinalized SSE buffer.
        let cleanText = CantripRichText.strippingHiddenProtocolFences(text, streaming: streaming)
        // Tab mentions read as a bold "@Label", linked when the tab can open from here.
        let markdown = ChatMarkdownImages.separatingBlocks(
            CantripTabMentions.markdown(cleanText) { mentionLinks?.canOpen($0) == true }
        )
        let segments = CantripRichText.displaySegments(markdown, messageID: messageID)
        // Canonical snapshots and turnComplete must flush even when another turn is queued
        // and the session itself is still marked streaming.
        let pacing = streaming && (messageID == nil || remote.liveStreamingText.text(for: messageID) != nil)
        VStack(alignment: .leading, spacing: size == .body ? 12 : 8) {
            ForEach(Array(segments.enumerated()), id: \.offset) { index, segment in
                let live = pacing && index == segments.count - 1
                switch segment {
                case .prose(let prose):
                    CantripMarkdownText(markdown: prose, size: size, secondary: secondary,
                                        messageID: messageID, streaming: live) { url in
                        _ = open(url)
                    }
                    .frame(maxWidth: proseMaxWidth ?? .infinity, alignment: .leading)
                case .code(let code, _):
                    CantripCodeBlockText(code: code, size: size, secondary: secondary, streaming: live)
                case .table(let table):
                    CantripMarkdownTable(markdown: table, size: size, secondary: secondary, messageID: messageID) { url in
                        _ = open(url)
                    }
                case .image(let line):
                    if loadsImages {
                        Markdown(line)
                            .markdownImageProvider(ChatPreviewImageProvider(images: images, remote: remote))
                            .environment(\.openURL, OpenURLAction { open($0) })
                    } else {
                        Label(ChatMarkdownImages.unloadedLabel(line), systemImage: "photo")
                            .font(size == .body ? .callout : .caption)
                            .foregroundStyle(.secondary)
                    }
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func open(_ url: URL) -> OpenURLAction.Result {
        // Image previews open here, without reaching the root's swipe check.
        guard CantripSwipeTaps.allowsTap() else { return .discarded }
        switch ChatPreviewLink.action(for: url, images: images) {
        case .preview(let source):
            ChatImageViewer.present(source, remote: remote, index: 0)
            return .handled
        case .discard:
            return .discarded
        case .inherited:
            openURL(url)
            return .handled
        }
    }
}

private struct ChatPreviewImageProvider: ImageProvider {
    let images: [ChatMessageImage]
    let remote: CantripRemoteModel

    @ViewBuilder func makeImage(url: URL?) -> some View {
        if let source = ChatMessageImage.preview(for: url, images: images) {
            ChatGeneratedImagePreview(source: source, remote: remote)
        } else if url?.scheme == "https" || url?.scheme == "http" {
            DefaultImageProvider().makeImage(url: url)
        } else {
            Label("Preview unavailable. The Mac shares PNG and JPEG images from any folder except Cantrip's private ones; older Mac apps may need an update.",
                  systemImage: "photo.badge.exclamationmark")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
    }
}

@MainActor
enum ChatImageClipboard {
    /// Optional test seam to capture copied images without touching the system pasteboard.
    static var writer: ((UIImage) -> Void)?

    static func copy(_ image: UIImage) {
        if let writer {
            writer(image)
        } else {
            UIPasteboard.general.image = image
        }
    }

    /// Loads the full-resolution image for `source` before copying, falling back to `fallback`
    /// if the full download fails so inline previews put crisp images on the clipboard.
    @discardableResult
    static func copy(
        _ source: ChatMessageImage,
        remote: CantripRemoteModel,
        fallback: UIImage? = nil
    ) async -> UIImage? {
        let resolved: UIImage?
        if let full = try? await ChatImageDecoder.load(source, remote: remote, thumbnail: false) {
            resolved = full
        } else {
            resolved = fallback
        }
        guard let resolved else { return nil }
        copy(resolved)
        return resolved
    }
}

struct ChatGeneratedImagePreview: View {
    let source: ChatMessageImage
    let remote: CantripRemoteModel
    @State private var image: UIImage?
    @State private var errorMessage: String?
    @State private var retry = 0
    @State private var viewerSource = CantripViewerSource()
    @State private var copied = false
    @State private var copyFeedbackTask: Task<Void, Never>?

    private var label: String {
        if let alt = source.altText, !alt.isEmpty { return alt }
        return "Generated image"
    }

    var body: some View {
        Button {
            guard CantripSwipeTaps.allowsTap() else { return }
            if let image {
                openFullImage(image)
            } else if errorMessage != nil { retry += 1 }
        } label: {
            Group {
                if let image {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .frame(maxWidth: 600, maxHeight: 360, alignment: .leading)
                        .cantripViewerSource(viewerSource)
                } else if let errorMessage {
                    VStack(alignment: .leading, spacing: 8) {
                        Label("Preview unavailable", systemImage: "photo.badge.exclamationmark")
                        Text(errorMessage).font(.callout)
                        Text("Tap to retry").font(.callout.weight(.semibold))
                    }
                    .padding()
                    .frame(maxWidth: 600, minHeight: 120, alignment: .leading)
                } else {
                    ProgressView("Loading preview...")
                        .frame(maxWidth: 600, minHeight: 160)
                }
            }
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .overlay(alignment: .topTrailing) {
                if copied {
                    Label("Copied", systemImage: "checkmark")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.white)
                        .padding(.horizontal, 10)
                        .padding(.vertical, 5)
                        .background(.black.opacity(0.72), in: Capsule())
                        .padding(8)
                        .allowsHitTesting(false)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let image {
                Button {
                    copyImage(fallback: image)
                } label: {
                    Label("Copy Image", systemImage: "doc.on.doc")
                }
                Button {
                    openFullImage(image)
                } label: {
                    Label("View Full Size", systemImage: "arrow.up.left.and.arrow.down.right")
                }
            }
        }
        .accessibilityLabel(label)
        .accessibilityValue(errorMessage ?? (image == nil ? "Loading" : ""))
        .accessibilityHint(errorMessage == nil ? "View full image. Pinch to zoom." : "Double-tap to retry loading")
        .accessibilityIdentifier("chat.generatedPreview")
        .cantripUsageTask(remote, id: "\(source.sessionID ?? "")/\(source.id)/\(retry)") {
            image = nil
            errorMessage = nil
            do {
                image = try await ChatImageDecoder.load(source, remote: remote, thumbnail: true)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
        .onDisappear { copyFeedbackTask?.cancel() }
    }

    private func openFullImage(_ placeholder: UIImage) {
        ChatImageViewer.present(source, remote: remote, index: 0,
                                placeholder: placeholder, sourceFrame: viewerSource.frame)
    }

    private func copyImage(fallback: UIImage) {
        copyFeedbackTask?.cancel()
        copyFeedbackTask = Task {
            guard await ChatImageClipboard.copy(source, remote: remote, fallback: fallback) != nil else { return }
            copied = true
            CantripAccessibility.announce("Copied image")
            try? await Task.sleep(for: .seconds(1.5)) // check:allow-timer: brief copied confirmation badge reset
            if !Task.isCancelled { copied = false }
        }
    }
}

struct ChatImageGallery: View {
    let images: [ChatMessageImage]
    let remote: CantripRemoteModel

    var body: some View {
        if !images.isEmpty {
            CantripPublishedValue(remote.$usageIdentity, initial: remote.usageIdentity) { identity in
                // A wrapping grid keeps all four attachments reachable on narrow phones.
                LazyVGrid(columns: [GridItem(.adaptive(minimum: 88, maximum: 104))], alignment: .leading) {
                    ForEach(Array(images.enumerated()), id: \.element.id) { index, image in
                        ChatImageThumbnail(source: image, remote: remote, index: index, size: 88)
                    }
                }
                .frame(maxWidth: 220, alignment: .leading)
                .id(identity)
            }
        }
    }
}

struct ChatImageThumbnail: View {
    let source: ChatMessageImage
    let remote: CantripRemoteModel
    let index: Int
    var size: CGFloat = 104
    @State private var image: UIImage?
    @State private var errorMessage: String?
    @State private var retry = 0
    @State private var viewerSource = CantripViewerSource()

    var body: some View {
        Button {
            if let image {
                ChatImageViewer.present(source, remote: remote, index: index,
                                        placeholder: image, sourceFrame: viewerSource.frame)
            } else if errorMessage != nil { retry += 1 }
        } label: {
            Group {
                if let image {
                    Image(uiImage: image).resizable().scaledToFill()
                } else if errorMessage != nil {
                    VStack(spacing: 4) {
                        Image(systemName: "photo.badge.exclamationmark")
                        Text("Retry").font(.caption)
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ProgressView()
                        .frame(maxWidth: .infinity, maxHeight: .infinity)
                }
            }
            .frame(width: size, height: size)
            .cantripViewerSource(viewerSource)
            .background(.quaternary)
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .contentShape(RoundedRectangle(cornerRadius: 10))
        }
        .buttonStyle(.plain)
        .contextMenu {
            if let image {
                Button {
                    Task {
                        if await ChatImageClipboard.copy(source, remote: remote, fallback: image) != nil {
                            CantripAccessibility.announce("Copied image")
                        }
                    }
                } label: {
                    Label("Copy Image", systemImage: "doc.on.doc")
                }
                Button {
                    ChatImageViewer.present(source, remote: remote, index: index,
                                            placeholder: image, sourceFrame: viewerSource.frame)
                } label: {
                    Label("View Full Size", systemImage: "arrow.up.left.and.arrow.down.right")
                }
            }
        }
        .accessibilityLabel("Attached image \(index + 1)")
        .accessibilityValue(errorMessage ?? (image == nil ? "Loading" : ""))
        .accessibilityHint(errorMessage == nil ? "View full image" : "Double-tap to retry loading")
        .cantripUsageTask(remote, id: "\(source.sessionID ?? "")/\(source.id)/\(retry)") {
            image = nil
            errorMessage = nil
            do {
                image = try await ChatImageDecoder.load(source, remote: remote, thumbnail: true)
            } catch is CancellationError {
                return
            } catch {
                errorMessage = error.localizedDescription
            }
        }
    }
}

/// A chat image (upload or Mac preview) in the shared full-screen viewer.
struct ChatImageViewer: View {
    let source: ChatMessageImage
    @ObservedObject var remote: CantripRemoteModel
    let index: Int
    var placeholder: UIImage?
    var sourceFrame: CGRect?
    var onDismiss: (() -> Void)?
    @Environment(\.dismiss) private var dismiss

    static func title(_ source: ChatMessageImage, index: Int) -> String {
        ChatMessageImage.validPreviewID(source.id) ? "Preview" : "Image \(index + 1)"
    }

    var body: some View {
        CantripImageViewer(
            title: Self.title(source, index: index),
            imageLabel: source.altText ?? "Attached image \(index + 1)",
            placeholder: placeholder, sourceFrame: sourceFrame,
            loadID: "\(remote.usageIdentity)/\(source.sessionID ?? "")/\(source.id)",
            load: { [source, remote] in try await ChatImageDecoder.load(source, remote: remote, thumbnail: false) },
            onDismiss: onDismiss ?? { dismiss() }
        )
    }

    @MainActor
    static func present(_ source: ChatMessageImage, remote: CantripRemoteModel, index: Int,
                        placeholder: UIImage? = nil, sourceFrame: CGRect? = nil) {
        CantripImageViewerPresenter.present(
            title: title(source, index: index),
            imageLabel: source.altText ?? "Attached image \(index + 1)",
            placeholder: placeholder, sourceFrame: sourceFrame,
            loadID: "\(remote.usageIdentity)/\(source.sessionID ?? "")/\(source.id)",
            load: { try await ChatImageDecoder.load(source, remote: remote, thumbnail: false) }
        )
    }
}

#if os(iOS)
final class ChatImageScrollView: UIScrollView, UIScrollViewDelegate {
    private let imageView = UIImageView()
    private var fittedSize: CGSize = .zero
    /// VoiceOver's two-finger scrub closes the viewer.
    var onEscape: (() -> Bool)?

    var image: UIImage? { imageView.image }

    override init(frame: CGRect) {
        super.init(frame: frame)
        delegate = self
        showsHorizontalScrollIndicator = false
        showsVerticalScrollIndicator = false
        contentInsetAdjustmentBehavior = .never
        imageView.contentMode = .scaleAspectFit
        addSubview(imageView)
        let doubleTap = UITapGestureRecognizer(target: self, action: #selector(toggleZoom(_:)))
        doubleTap.numberOfTapsRequired = 2
        addGestureRecognizer(doubleTap)
        isAccessibilityElement = true
        accessibilityTraits = [.image, .adjustable]
        accessibilityHint = "Pinch or double-tap to zoom. Drag to pan."
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) has not been implemented") }

    func setImage(_ image: UIImage) {
        guard imageView.image !== image else { return }
        imageView.image = image
        fittedSize = .zero
        setNeedsLayout()
    }

    override func layoutSubviews() {
        super.layoutSubviews()
        guard let image = imageView.image, bounds.width > 0, bounds.height > 0 else { return }
        if fittedSize != bounds.size {
            fittedSize = bounds.size
            minimumZoomScale = 1
            maximumZoomScale = max(1, maximumZoomScale)
            zoomScale = 1
            imageView.frame = CGRect(origin: .zero, size: image.size)
            let fit = min(bounds.width / image.size.width, bounds.height / image.size.height)
            minimumZoomScale = fit
            maximumZoomScale = max(1, fit * 6)
            zoomScale = fit
        }
        centerImage()
    }

    func viewForZooming(in scrollView: UIScrollView) -> UIView? { imageView }
    func scrollViewDidZoom(_ scrollView: UIScrollView) { centerImage() }

    private func centerImage() {
        imageView.center = CGPoint(
            x: max(contentSize.width, bounds.width) / 2,
            y: max(contentSize.height, bounds.height) / 2
        )
        accessibilityValue = "\(Int(zoomScale / max(minimumZoomScale, 0.001) * 100)) percent"
    }

    override func accessibilityPerformEscape() -> Bool { onEscape?() ?? false }

    override func accessibilityIncrement() {
        setZoomScale(min(maximumZoomScale, zoomScale * 2), animated: true)
    }

    override func accessibilityDecrement() {
        setZoomScale(max(minimumZoomScale, zoomScale / 2), animated: true)
    }

    @objc private func toggleZoom(_ gesture: UITapGestureRecognizer) {
        guard zoomScale <= minimumZoomScale * 1.01 else {
            setZoomScale(minimumZoomScale, animated: true)
            return
        }
        let scale = min(maximumZoomScale, minimumZoomScale * 3)
        let point = gesture.location(in: imageView)
        let size = CGSize(width: bounds.width / scale, height: bounds.height / scale)
        zoom(to: CGRect(x: point.x - size.width / 2, y: point.y - size.height / 2,
                        width: size.width, height: size.height), animated: true)
    }
}
#endif
