import Foundation
import ImageIO
import UniformTypeIdentifiers

// session.image   {session, data(base64), format}   imageSaved {path}

/// What an image sent with a phone message may cost, on both ends.
///
/// Stated once here so the phone's encoder and the Mac's refusal agree on one number, the same
/// arrangement `FileLimits` and `PhoneLogLimits` have.
public enum PromptImageLimits {
    /// The most bytes one image may be on the wire. Base64 grows it by a third, which keeps a
    /// request well under `TimelineLimits.maximumMessageSize` (4 MB).
    public static let maxBytes = 2_097_152
    /// The long side the phone scales an image down to. Larger than an agent's own image
    /// input uses, so nothing the agent could read is lost, and small enough that a 48 MP photo
    /// is a few hundred kilobytes over cellular rather than tens of megabytes.
    public static let maxPixel = 2048
    /// The most images one message may carry.
    public static let maxPerMessage = 6
}

/// The pure half of sending an image with a message: encoding it to fit the wire, and
/// writing the path the Mac answered with into the text that is typed.
///
/// **The image travels as a path in the text, not as an attachment.** Every agent Flight Deck
/// types into reads a file it is told about, and none of them takes an image through its pty.
/// So the Mac writes the image into the tab's directory, the phone puts that path in the
/// message, and the agent opens it. The text is also what the phone's outbox looks for in the
/// transcript, so a message with an image confirms the same way as one without.
public enum PromptImages {
    /// One line per image, in the form the agent reads as "look at this file".
    public static func line(for path: String) -> String { "[Image: \(path)]" }

    /// `draft`, then a blank line, then one line per image. With no draft the image lines are
    /// the whole message.
    public static func message(_ draft: String, paths: [String]) -> String {
        guard !paths.isEmpty else { return draft }
        let lines = paths.map(line(for:)).joined(separator: "\n")
        let text = draft.trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? lines : text + "\n\n" + lines
    }

    /// An encoded image, ready for `FleetRequest.imageUpload`.
    public struct Encoded: Equatable, Sendable {
        public let data: Data
        /// `png` or `jpeg`.
        public let format: String
        public let pixelWidth: Int
        public let pixelHeight: Int
    }

    /// `data` (any format ImageIO reads: PNG, JPEG, HEIC, GIF, TIFF, WebP) scaled to fit
    /// `PromptImageLimits.maxPixel` on its long side, rotated upright, and encoded to fit
    /// `PromptImageLimits.maxBytes`. `nil` when `data` is not an image, or no encoding fits.
    ///
    /// A PNG stays a PNG when it fits, because a screenshot is the common paste and its text
    /// blurs as JPEG. Anything else, and a PNG that does not fit, is JPEG at falling quality.
    public static func encode(_ data: Data, maxPixel: Int = PromptImageLimits.maxPixel,
                              maxBytes: Int = PromptImageLimits.maxBytes) -> Encoded? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0 else { return nil }
        let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any] ?? [:]
        let width = properties[kCGImagePropertyPixelWidth] as? Int ?? maxPixel
        let height = properties[kCGImagePropertyPixelHeight] as? Int ?? maxPixel
        let options: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceShouldCacheImmediately: true,
            kCGImageSourceThumbnailMaxPixelSize: max(1, min(maxPixel, max(width, height))),
        ]
        guard let image = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary)
        else { return nil }

        let isPNG = (CGImageSourceGetType(source) as String?) == UTType.png.identifier
        if isPNG, let png = encoded(image, as: .png, quality: nil), png.count <= maxBytes {
            return Encoded(data: png, format: "png", pixelWidth: image.width, pixelHeight: image.height)
        }
        for quality in [0.85, 0.7, 0.55, 0.4] {
            if let jpeg = encoded(image, as: .jpeg, quality: quality), jpeg.count <= maxBytes {
                return Encoded(data: jpeg, format: "jpeg", pixelWidth: image.width, pixelHeight: image.height)
            }
        }
        return nil
    }

    private static func encoded(_ image: CGImage, as type: UTType, quality: Double?) -> Data? {
        let out = NSMutableData()
        guard let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)
        else { return nil }
        var properties: [CFString: Any] = [:]
        if let quality { properties[kCGImageDestinationLossyCompressionQuality] = quality }
        CGImageDestinationAddImage(destination, image, properties as CFDictionary)
        guard CGImageDestinationFinalize(destination) else { return nil }
        return out as Data
    }

    /// The file extension for image bytes the Mac was sent, read from the bytes and not from
    /// the phone's `format`: `nil` when they are not an image ImageIO can read.
    public static func fileExtension(of data: Data) -> String? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              CGImageSourceGetCount(source) > 0,
              let identifier = CGImageSourceGetType(source) as String?,
              let type = UTType(identifier), type.conforms(to: .image) else { return nil }
        if type == .jpeg { return "jpg" }
        return type.preferredFilenameExtension
    }
}
