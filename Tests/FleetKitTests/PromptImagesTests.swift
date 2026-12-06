import CoreGraphics
import FleetKit
import ImageIO
import UniformTypeIdentifiers
import XCTest

/// `session.image`: the wire shapes, the message text the paths go into, and the encoder that
/// makes a pasted image fit the wire.
final class PromptImagesTests: XCTestCase {
    // MARK: Wire

    func testTheRequestAndReplyRoundTrip() throws {
        let request = FleetRequest.imageUpload(session: UUID(), data: Data([1, 2, 3]), format: "png")
        let data = try JSONEncoder().encode(request)
        let json = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(json["op"] as? String, "session.image")
        XCTAssertEqual(json["data"] as? String, "AQID", "bytes travel as base64")
        XCTAssertEqual(try JSONDecoder().decode(FleetRequest.self, from: data), request)

        let frame = ServerFrame.imageSaved(cid: 9, path: "/p/.flightdeck/phone-images/a.png")
        let back = try JSONDecoder().decode(ServerFrame.self, from: JSONEncoder().encode(frame))
        XCTAssertEqual(back, frame)
        XCTAssertEqual(back.correlationID, 9)
        XCTAssertFalse(back.continuesStream)
    }

    /// The largest image the phone may send still fits one socket message once base64'd.
    func testTheLargestImageFitsOneMessage() throws {
        let request = FleetRequest.imageUpload(
            session: UUID(), data: Data(count: PromptImageLimits.maxBytes), format: "jpeg")
        XCTAssertLessThan(try JSONEncoder().encode(request).count, TimelineLimits.maximumMessageSize)
    }

    // MARK: Message

    func testTheMessageIsTheDraftThenALinePerImage() {
        XCTAssertEqual(PromptImages.message("What's wrong here?\n", paths: ["/a.png", "/b.jpg"]),
                       "What's wrong here?\n\n[Image: /a.png]\n[Image: /b.jpg]")
    }

    func testWithNoDraftTheImagesAreTheMessage() {
        XCTAssertEqual(PromptImages.message("  ", paths: ["/a.png"]), "[Image: /a.png]")
        XCTAssertNotNil(PromptText(PromptImages.message("", paths: ["/a.png"])))
    }

    func testWithNoImagesTheDraftIsUntouched() {
        XCTAssertEqual(PromptImages.message("  hi  ", paths: []), "  hi  ")
    }

    // MARK: Encoding

    func testASmallPNGStaysAPNG() throws {
        let encoded = try XCTUnwrap(PromptImages.encode(Self.image(width: 300, height: 200, as: .png)))
        XCTAssertEqual(encoded.format, "png")
        XCTAssertEqual(encoded.pixelWidth, 300)
        XCTAssertEqual(encoded.pixelHeight, 200)
        XCTAssertEqual(PromptImages.fileExtension(of: encoded.data), "png")
    }

    func testALargeImageIsScaledToTheLongSide() throws {
        let encoded = try XCTUnwrap(PromptImages.encode(Self.image(width: 4000, height: 1000, as: .jpeg)))
        XCTAssertEqual(encoded.format, "jpeg")
        XCTAssertEqual(encoded.pixelWidth, PromptImageLimits.maxPixel)
        XCTAssertEqual(encoded.pixelHeight, PromptImageLimits.maxPixel / 4)
        XCTAssertLessThanOrEqual(encoded.data.count, PromptImageLimits.maxBytes)
        XCTAssertEqual(PromptImages.fileExtension(of: encoded.data), "jpg")
    }

    /// A PNG too big for the wire falls back to JPEG rather than failing.
    func testAPNGOverTheLimitBecomesAJPEG() throws {
        let png = Self.image(width: 600, height: 600, as: .png, noisy: true)
        let encoded = try XCTUnwrap(PromptImages.encode(png, maxBytes: 200_000))
        XCTAssertEqual(encoded.format, "jpeg")
        XCTAssertLessThanOrEqual(encoded.data.count, 200_000)
    }

    func testBytesThatAreNotAnImageAreRefused() {
        XCTAssertNil(PromptImages.encode(Data("not an image".utf8)))
        XCTAssertNil(PromptImages.fileExtension(of: Data("not an image".utf8)))
    }

    // MARK: Fixtures

    /// An RGB image of the given size. `noisy` fills it with pseudo-random pixels, which PNG
    /// cannot compress.
    static func image(width: Int, height: Int, as type: UTType, noisy: Bool = false) -> Data {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        var seed: UInt32 = 12345
        for i in stride(from: 0, to: pixels.count, by: 4) {
            if noisy {
                for c in 0..<3 {
                    seed = seed &* 1_103_515_245 &+ 12345
                    pixels[i + c] = UInt8(truncatingIfNeeded: seed >> 16)
                }
            } else {
                pixels[i] = UInt8((i / 4) % width * 255 / max(1, width - 1))
                pixels[i + 1] = 128
                pixels[i + 2] = 64
            }
            pixels[i + 3] = 255
        }
        let context = CGContext(data: &pixels, width: width, height: height, bitsPerComponent: 8,
                                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                                bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        let image = context.makeImage()!
        let out = NSMutableData()
        let destination = CGImageDestinationCreateWithData(out, type.identifier as CFString, 1, nil)!
        CGImageDestinationAddImage(destination, image, nil)
        CGImageDestinationFinalize(destination)
        return out as Data
    }
}
