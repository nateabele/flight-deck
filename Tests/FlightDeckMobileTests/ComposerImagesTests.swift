import FleetKit
import SwiftUI
import UIKit
import XCTest
@testable import FlightDeckMobile

/// The composer's images: each is encoded and sent when it is added, Send waits until every
/// one is on the Mac, and a failure says why and can be sent again.
@MainActor
final class ComposerImagesTests: XCTestCase {
    static let png = UIGraphicsImageRenderer(size: CGSize(width: 40, height: 30)).image { context in
        UIColor.systemTeal.setFill()
        context.fill(CGRect(x: 0, y: 0, width: 40, height: 30))
    }.pngData()!

    private func settle(_ images: ComposerImages, file: StaticString = #filePath, line: UInt = #line) async {
        for _ in 0..<400 where images.items.contains(where: { $0.state == .uploading }) {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    func testAnAddedImageIsSentAndItsPathKept() async {
        let images = ComposerImages()
        var sent: [PromptImages.Encoded] = []
        images.add(Self.png) { sent.append($0); return .success("/p/.flightdeck/phone-images/a.png") }
        XCTAssertFalse(images.isSettled, "uploading until the Mac answers")
        await settle(images)
        XCTAssertTrue(images.isSettled)
        XCTAssertEqual(images.paths, ["/p/.flightdeck/phone-images/a.png"])
        XCTAssertEqual(sent.map(\.format), ["png"])
        XCTAssertNotNil(images.items.first?.thumbnail)
    }

    func testAFailureSaysWhyAndCanBeSentAgain() async {
        let images = ComposerImages()
        images.add(Self.png) { _ in .failure(.server(code: "unsupported")) }
        await settle(images)
        XCTAssertFalse(images.isSettled, "a failed image holds Send")
        XCTAssertEqual(images.items.first?.state, .failed("Your Mac needs a newer Flight Deck to take images."))
        let id = images.items[0].id
        images.retry(id) { _ in .success("/p/b.png") }
        await settle(images)
        XCTAssertEqual(images.paths, ["/p/b.png"])
    }

    func testBytesThatAreNotAnImageFailWithoutBeingSent() async {
        let images = ComposerImages()
        var calls = 0
        images.add(Data("text".utf8)) { _ in calls += 1; return .success("/x") }
        for _ in 0..<200 where images.items.first?.state == .uploading { try? await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(calls, 0)
        XCTAssertEqual(images.items.first?.state, .failed("This isn't an image Flight Deck can send."))
    }

    func testRemovingAndClearing() async {
        let images = ComposerImages()
        images.add(Self.png) { _ in .success("/a") }
        images.add(Self.png) { _ in .success("/b") }
        await settle(images)
        images.remove(images.items[0].id)
        XCTAssertEqual(images.paths, ["/b"])
        images.clear()
        XCTAssertTrue(images.isEmpty)
        XCTAssertTrue(images.isSettled, "no images is nothing to wait for")
    }

    func testNoMoreThanTheLimitPerMessage() {
        let images = ComposerImages()
        for _ in 0..<(PromptImageLimits.maxPerMessage + 2) { images.add(Self.png) { _ in .success("/a") } }
        XCTAssertEqual(images.items.count, PromptImageLimits.maxPerMessage)
        XCTAssertEqual(images.remaining, 0)
    }

    /// A model holding images is not evicted, or the images would be lost with it.
    func testImagesKeepTheModel() {
        let model = SessionTimelineModel(sessionID: UUID(), fleet: ComposerImagesRenderHarness.Fleet())
        XCTAssertFalse(model.hasOutstandingWork)
        model.images.add(Self.png) { _ in .success("/a") }
        XCTAssertTrue(model.hasOutstandingWork)
    }

    // MARK: Paste

    private func pasteboard() -> UIPasteboard {
        let board = UIPasteboard.withUniqueName()
        addTeardownBlock { @MainActor in UIPasteboard.remove(withName: board.name) }
        return board
    }

    /// A screenshot's own PNG bytes come through untouched; an item holding only a `UIImage`
    /// comes through as PNG; text is not an image.
    func testThePasteboardsImagesAreRead() {
        let board = pasteboard()
        board.items = [["public.png": Self.png], ["public.utf8-plain-text": "hello"]]
        XCTAssertEqual(ComposerImages.images(on: board), [Self.png])

        board.image = UIImage(data: Self.png)
        let read = ComposerImages.images(on: board)
        XCTAssertEqual(read.count, 1)
        XCTAssertEqual(PromptImages.fileExtension(of: read[0]), "png")

        board.string = "just text"
        XCTAssertEqual(ComposerImages.images(on: board), [])
    }

    /// The field's own Paste: offered for an image alone, takes the image and leaves the
    /// text as it was, and is text-only when the composer cannot take an image.
    func testTheFieldsPasteTakesAnImage() {
        let board = pasteboard()
        board.image = UIImage(data: Self.png)
        let view = ImagePastingTextView()
        view.pasteboard = board
        view.text = "look at this"
        var pasted: [[Data]] = []
        view.onPasteImages = { pasted.append($0) }
        XCTAssertTrue(view.canPerformAction(#selector(UIResponderStandardEditActions.paste(_:)), withSender: nil))
        view.paste(nil)
        XCTAssertEqual(pasted.count, 1)
        XCTAssertEqual(pasted.first?.count, 1)
        XCTAssertEqual(view.text, "look at this", "an image is not pasted as text")

        board.items = [["public.png": Self.png], ["public.png": Self.png]]
        view.paste(nil)
        XCTAssertEqual(pasted.last?.count, 2, "every image on the clipboard")
    }

    /// One line when empty, the text's height as it grows, six whole lines and scrolling past
    /// that, and back to one line once it is cleared. Measured with scrolling on, as the field
    /// always is.
    func testTheFieldGrowsToSixLinesThenScrolls() {
        let view = ImagePastingTextView()
        view.font = .preferredFont(forTextStyle: .body)
        view.textContainerInset = .zero
        view.textContainer.lineFragmentPadding = 0
        view.isScrollEnabled = true
        let width: CGFloat = 280
        let bounds = ComposerTextView.lineBounds(font: view.font!, width: width, maxLines: 6)
        XCTAssertGreaterThan(bounds.cap, bounds.one * 5.5, "six whole lines, not five and a bit")

        let empty = ComposerTextView.height(of: view, width: width, maxLines: 6)
        XCTAssertEqual(empty.height, bounds.one)
        XCTAssertFalse(empty.scrolls)

        view.text = "one\ntwo\nthree"
        let three = ComposerTextView.height(of: view, width: width, maxLines: 6)
        XCTAssertGreaterThan(three.height, bounds.one * 2.5)
        XCTAssertLessThan(three.height, bounds.cap)
        XCTAssertFalse(three.scrolls)

        view.text = (1...6).map(String.init).joined(separator: "\n")
        XCTAssertFalse(ComposerTextView.height(of: view, width: width, maxLines: 6).scrolls, "six lines fit")

        view.text = (1...20).map(String.init).joined(separator: "\n")
        let long = ComposerTextView.height(of: view, width: width, maxLines: 6)
        XCTAssertEqual(long.height, bounds.cap)
        XCTAssertTrue(long.scrolls)

        view.text = ""
        XCTAssertEqual(ComposerTextView.height(of: view, width: width, maxLines: 6).height, bounds.one)
    }
}

/// Draws the composer with images as the phone shows them: sending, sent, and failed, and
/// empty, with its placeholder. **Not a test; it asserts nothing**, as `CommandRenderHarness`.
/// Skipped unless `RENDER_IMAGES` is an absolute output directory, or an empty `.render` file
/// exists in `DerivedData/image-renders-ios`.
@MainActor
final class ComposerImagesRenderHarness: XCTestCase {
    final class Fleet: TimelinePaging, PromptSending, PromptAnswering, PresenceReporting {
        func timelinePage(_ request: FleetRequest,
                          then completion: @escaping (Result<TimelinePage, FleetRequestError>) -> Void) {}
        func markRead(_ id: UUID) {}
        func sendPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func answerPrompt(_ command: FleetCommand, then completion: @escaping (Result<Void, FleetRequestError>) -> Void) {}
        func viewing(_ session: UUID?) {}
    }

    private var directory: URL? {
        if let value = ProcessInfo.processInfo.environment["RENDER_IMAGES"], value.hasPrefix("/") {
            return URL(fileURLWithPath: value, isDirectory: true)
        }
        let marked = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("DerivedData/image-renders-ios", isDirectory: true)
        return FileManager.default.fileExists(atPath: marked.appendingPathComponent(".render").path) ? marked : nil
    }

    private func photo(_ color: UIColor, _ size: CGSize) -> Data {
        UIGraphicsImageRenderer(size: size).image { context in
            color.setFill()
            context.fill(CGRect(origin: .zero, size: size))
            UIColor.white.setFill()
            context.fill(CGRect(x: size.width * 0.2, y: size.height * 0.3, width: size.width * 0.6, height: size.height * 0.1))
        }.jpegData(compressionQuality: 0.9)!
    }

    func testDrawImages() async throws {
        try XCTSkipUnless(directory != nil, "set RENDER_IMAGES to draw the composer with images")
        let directory = self.directory!
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)

        let session = WireSession(id: UUID(), title: "Paste Images", agent: "claude",
                                  activity: "idle", waitingFor: nil, subagentCount: 0,
                                  hasBackgroundWork: false, apiError: nil)
        let upload: ComposerImages.Upload = { _ in .success("/p/.flightdeck/phone-images/a.png") }
        let model = SessionTimelineModel(sessionID: session.id, fleet: Fleet())
        model.draft = "Why does the header overlap the list here?"
        model.images.add(photo(.systemIndigo, CGSize(width: 1200, height: 900))) { _ in .success("/p/a.jpg") }
        model.images.add(photo(.systemOrange, CGSize(width: 900, height: 1600))) { _ in .failure(.disconnected) }
        model.images.add(photo(.systemGreen, CGSize(width: 1600, height: 1000))) { _ in
            try? await Task.sleep(for: .seconds(600)); return .success("/p/c.jpg")
        }
        for _ in 0..<300 where model.images.items.contains(where: { $0.thumbnail == nil })
            || !model.images.items.prefix(2).allSatisfy({ $0.state != .uploading }) {
            try? await Task.sleep(for: .milliseconds(10))
        }

        let empty = SessionTimelineModel(sessionID: session.id, fleet: Fleet())

        for style in [UIUserInterfaceStyle.light, .dark] {
            let name = style == .light ? "light" : "dark"
            let composer = PromptComposer(session: session, model: model, uploadImage: upload)
            try write(await image(of: composer, style: style, width: 393), "images-\(name).png", to: directory)
            let bare = PromptComposer(session: session, model: empty, uploadImage: upload)
            try write(await image(of: bare, style: style, width: 393), "empty-\(name).png", to: directory)
        }
        model.images.clear()
    }

    private func write(_ image: UIImage, _ file: String, to directory: URL) throws {
        try XCTUnwrap(image.pngData()).write(to: directory.appendingPathComponent(file))
        print("RENDERED \(file) \(Int(image.size.width))x\(Int(image.size.height))")
    }

    /// As `CommandRenderHarness`'s, with a beat for the thumbnails and layout to land.
    private func image(of view: some View, style: UIUserInterfaceStyle, width: CGFloat) async -> UIImage {
        let controller = UIHostingController(rootView: view.frame(width: width))
        controller.safeAreaRegions = []
        controller.overrideUserInterfaceStyle = style
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: width, height: 400))
        window.rootViewController = controller
        window.overrideUserInterfaceStyle = style
        window.isHidden = false
        window.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(300))
        let fitted = controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude))
        let size = CGSize(width: width, height: ceil(fitted.height))
        controller.view.backgroundColor = .systemBackground
        window.frame = CGRect(origin: .zero, size: size)
        controller.view.frame = CGRect(origin: .zero, size: size)
        window.layoutIfNeeded()
        try? await Task.sleep(for: .milliseconds(100))
        return UIGraphicsImageRenderer(size: size).image { _ in
            controller.view.drawHierarchy(in: controller.view.bounds, afterScreenUpdates: true)
        }
    }
}
