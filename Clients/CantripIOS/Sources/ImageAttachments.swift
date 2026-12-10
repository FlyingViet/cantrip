import Foundation
import ImageIO
#if canImport(UIKit)
import UIKit
#endif
import UniformTypeIdentifiers

struct ChatImageAttachment: Identifiable, Equatable, Sendable {
    let id = UUID()
    let data: Data

    var preview: UIImage? { UIImage(data: data) }
}

struct ChatMessageImage: Codable, Equatable, Identifiable, Sendable {
    let id: String
    var sessionID: String?
    var data: Data?
    var altText: String?

    init(id: String, sessionID: String? = nil, data: Data? = nil, altText: String? = nil) {
        self.id = id
        self.sessionID = sessionID
        self.data = data
        self.altText = altText
    }

    init(_ attachment: ChatImageAttachment) {
        self.init(id: attachment.id.uuidString, data: attachment.data)
    }

    func inSession(_ id: String) -> Self {
        Self(id: self.id, sessionID: id, altText: altText)
    }

    static func validRemoteID(_ id: String) -> Bool {
        if validPreviewID(id) { return true }
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        return parts.count == 2 && UUID(uuidString: String(parts[0])) != nil
            && (1...ImageAttachmentProcessor.maximumCount).contains {
                parts[1] == "image-\($0).jpg"
            }
    }

    static func validPreviewID(_ id: String) -> Bool {
        let parts = id.split(separator: "/", omittingEmptySubsequences: false)
        guard parts.count == 3, parts[0] == "previews", UUID(uuidString: String(parts[1])) != nil,
              parts[2].hasSuffix(".jpg") else { return false }
        let hash = parts[2].dropLast(4)
        return hash.count == 64 && hash.utf8.allSatisfy { (48...57).contains($0) || (97...102).contains($0) }
    }

    static func preview(for url: URL?, images: [Self]) -> Self? {
        guard let url, url.scheme == "cantrip-preview", url.host == "image",
              url.query == nil, url.fragment == nil, url.user == nil, url.password == nil,
              url.port == nil else { return nil }
        let id = String(url.path.dropFirst())
        guard validPreviewID(id) else { return nil }
        return images.first { $0.id == id }
    }
}

enum GeneratedImagePreview {
    static let maximumImageBytes = 4 << 20
    static let maximumDimension = 4096
    static let thumbnailDimension = 960
}

enum ImageAttachmentError: LocalizedError {
    case invalidImage
    case tooLarge
    case tooMany
    case emptyClipboard

    var errorDescription: String? {
        switch self {
        case .invalidImage: return "This file could not be read as an image."
        case .tooLarge: return "This image is too large. Choose a smaller image or crop it first."
        case .tooMany: return "You can attach up to four images per message."
        case .emptyClipboard: return "Copy a photo or screenshot first, then tap Paste Image."
        }
    }
}

enum ImageAttachmentProcessor {
    static let maximumCount = 4
    static let maximumSourceBytes = 30 << 20
    static let maximumImageBytes = 1 << 20
    static let maximumDimension = 2048

    static func prepare(_ data: Data) throws -> ChatImageAttachment {
        guard data.count <= maximumSourceBytes else { throw ImageAttachmentError.tooLarge }
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let image = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maximumDimension,
                kCGImageSourceShouldCacheImmediately: true,
              ] as CFDictionary) else { throw ImageAttachmentError.invalidImage }

        // Re-encode oriented pixels only, without the original photo's metadata.
        for quality in [0.9, 0.75, 0.6, 0.45] {
            let output = NSMutableData()
            guard let destination = CGImageDestinationCreateWithData(
                output, UTType.jpeg.identifier as CFString, 1, nil
            ) else { throw ImageAttachmentError.invalidImage }
            CGImageDestinationAddImage(destination, image, [
                kCGImageDestinationLossyCompressionQuality: quality
            ] as CFDictionary)
            guard CGImageDestinationFinalize(destination) else {
                throw ImageAttachmentError.invalidImage
            }
            if output.length <= maximumImageBytes {
                return ChatImageAttachment(data: output as Data)
            }
        }
        throw ImageAttachmentError.tooLarge
    }

    static func readFile(_ url: URL) throws -> Data {
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
           size > maximumSourceBytes {
            throw ImageAttachmentError.tooLarge
        }
        return try Data(contentsOf: url, options: .mappedIfSafe)
    }
}

/// What Cantrip's panel on a Mac sends along to that same Mac (`supportsMacContext`): the text
/// selected in the frontmost app and the screenshots the app took as the panel opened. The Mac
/// accepts it only from its own app (the local client key), so it never goes to another Mac.
struct CantripMacContext: Encodable, Equatable {
    struct Selection: Encodable, Equatable {
        let text: String
        let appName: String
    }

    struct Screenshot: Encodable, Equatable {
        let path: String
        let index: Int
        let isMain: Bool
    }

    var selection: Selection?
    var screenshots: [Screenshot] = []

    /// The selection as text in the message, for a Mac that can't take `macContext` (another Mac,
    /// or one from before it), worded like the Mac's own panel words it.
    static func inline(_ selection: Selection, after text: String) -> String {
        let quoted = String(selection.text.prefix(4000))
        return text + "\n\n(Selected text from \(selection.appName), which my request refers to:\n\"\"\"\n\(quoted)\n\"\"\")"
    }
}

struct CantripMessageBody: Encodable {
    struct ReplyTo: Codable, Equatable, Sendable {
        let messageID: String
        var quote: String? = nil
        var sourceSessionID: String? = nil
    }

    let text: String
    let mode: String
    let images: [ImageUpload]?
    let videoID: String?
    /// Uploaded files the Mac attaches to this prompt; omitted when there are none.
    let fileIDs: [String]?
    let inputRequestID: UUID?
    /// Where this device is (Settings › Location); omitted while sharing is off.
    let location: CantripClientLocation?
    /// Only from Cantrip's panel to its own Mac; omitted otherwise.
    let macContext: CantripMacContext?
    /// Explicit quote-reply to a specific earlier response; omitted when not replying.
    let replyTo: ReplyTo?
    /// Client-generated UUID for host-side idempotent deduplication across retries.
    let clientMessageID: UUID?

    struct ImageUpload: Encodable {
        let data: Data
    }

    init(text: String, mode: CantripDeliveryMode, images: [ChatImageAttachment], videoID: String? = nil,
         fileIDs: [String] = [], inputRequestID: UUID? = nil, location: CantripClientLocation? = nil,
         macContext: CantripMacContext? = nil, replyTo: ReplyTo? = nil,
         clientMessageID: UUID? = nil) {
        self.text = text
        self.mode = mode.rawValue
        self.images = images.isEmpty ? nil : images.map { ImageUpload(data: $0.data) }
        self.videoID = videoID
        self.fileIDs = fileIDs.isEmpty ? nil : fileIDs
        self.inputRequestID = inputRequestID
        self.location = location
        self.macContext = macContext
        self.replyTo = replyTo
        self.clientMessageID = clientMessageID
    }
}
