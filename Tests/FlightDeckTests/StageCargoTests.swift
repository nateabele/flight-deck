import XCTest
@testable import FlightDeck

/// The files the person brings: copied in, told to the agent, taken out again.
@MainActor
final class StageCargoTests: XCTestCase {
    private var temp: URL!, root: URL!, desk: URL!
    private var cargo: StageCargo!
    private let files = FileManager.default

    override func setUpWithError() throws {
        temp = files.temporaryDirectory.appendingPathComponent("cargo \(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        (root, desk) = (temp.appendingPathComponent("shop", isDirectory: true), temp.appendingPathComponent("desk", isDirectory: true))
        for folder in [root!, desk!, temp.appendingPathComponent("trash")] { try files.createDirectory(at: folder, withIntermediateDirectories: true) }
        cargo = StageCargo(trash: { [temp, files] file in
            let to = temp!.appendingPathComponent("trash/\(UUID().uuidString) \(file.lastPathComponent)")
            try files.moveItem(at: file, to: to)
            return to
        })
        cargo.look(in: root)
    }

    override func tearDownWithError() throws { try files.removeItem(at: temp) }

    private func file(_ name: String, _ text: String = "x") throws -> URL {
        let url = desk.appendingPathComponent(name)
        try Data(text.utf8).write(to: url)
        return url
    }
    private func add(_ urls: URL...) async { cargo.add(urls); await cargo.settle() }
    private var inside: [String] { ((try? files.contentsOfDirectory(atPath: root.appendingPathComponent("your-files").path)) ?? []).sorted() }

    func testFilesAreCopiedAndTheOriginalsStay() async throws {
        let logo = try file("logo.png"), menu = try file("menu.pdf")
        await add(logo, menu)
        XCTAssertEqual(inside, ["logo.png", "menu.pdf"])
        XCTAssertTrue(files.fileExists(atPath: logo.path))
        XCTAssertEqual(Set(cargo.files.map(\.lastPathComponent)), ["logo.png", "menu.pdf"])
        XCTAssertEqual(cargo.news, "I added logo.png and menu.pdf. They are in the your-files folder.")
        cargo.wereTold()
        XCTAssertNil(cargo.news, "once")
        XCTAssertEqual(cargo.told, 2)
    }

    func testASecondFileOfTheSameNameIsKeptBesideTheFirst() async throws {
        let logo = try file("logo.png", "one")
        await add(logo)
        try Data("two".utf8).write(to: logo)
        await add(logo)
        XCTAssertEqual(inside, ["logo 2.png", "logo.png"])
        XCTAssertEqual(try String(contentsOf: root.appendingPathComponent("your-files/logo.png"), encoding: .utf8), "one")
    }

    func testManyFilesAreToldInOneShortSentence() async throws {
        cargo.add(try (1...8).map { try file("photo\($0).jpg") })
        await cargo.settle()
        XCTAssertEqual(cargo.news, "I added 8 files, such as photo1.jpg, photo2.jpg, photo3.jpg. They are in the your-files folder.")
    }

    /// The sentence is typed into a terminal.
    func testANameCannotBringALineOrAHiddenCharacter() async throws {
        await add(try file("a\nrm -rf b\u{200B}.txt"), try file(".env"))
        let news = try XCTUnwrap(cargo.news)
        XCTAssertFalse(news.contains(where: \.isNewline), news)
        XCTAssertFalse(news.contains("\u{200B}"), news)
        XCTAssertTrue(inside.contains("env"), "seen on the belt and in Finder: \(inside)")
    }

    func testTheProductCannotBeDroppedIntoItself() async throws {
        await add(root)
        XCTAssertEqual(inside, [])
        XCTAssertEqual(cargo.refusal, .init(name: "shop", reason: "It holds this product.", added: 0))
        await add(temp, try file("logo.png"))
        XCTAssertEqual(inside, ["logo.png"])
        XCTAssertEqual(cargo.refusal?.added, 1)
        XCTAssertTrue(StageBeltFace.words(for: try XCTUnwrap(cargo.refusal)).hasSuffix("The rest did."))
    }

    func testAFileThatIsTooBigStaysOut() async throws {
        let film = try file("holiday.mov"), handle = try FileHandle(forWritingTo: film)
        try handle.truncate(atOffset: UInt64(StageCargo.largest) + 1)   // takes no room on the disk
        try handle.close()
        await add(film, try file("logo.png"))
        XCTAssertEqual(inside, ["logo.png"])
        XCTAssertEqual(cargo.refusal, .init(name: "holiday.mov", reason: "Files can be up to 500 MB.", added: 1))
        XCTAssertEqual(cargo.news, "I added logo.png. It is in the your-files folder.")
    }

    func testAFolderGoesInWhole() async throws {
        let photos = desk.appendingPathComponent("photos")
        try files.createDirectory(at: photos, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: photos.appendingPathComponent("a.jpg"))
        await add(photos)
        XCTAssertTrue(files.fileExists(atPath: root.appendingPathComponent("your-files/photos/a.jpg").path))
    }

    /// A project somebody else made could have a link of that name in it.
    func testALinkInPlaceOfTheFolderIsNotFollowed() async throws {
        try files.createSymbolicLink(at: root.appendingPathComponent("your-files"), withDestinationURL: desk)
        let logo = temp.appendingPathComponent("logo.png")
        try Data("x".utf8).write(to: logo)
        await add(logo)
        XCTAssertFalse(files.fileExists(atPath: desk.appendingPathComponent("logo.png").path))
        XCTAssertNotNil(cargo.refusal)
    }

    func testTakingOutAndUndoing() async throws {
        await add(try file("logo.png"), try file("menu.pdf"))
        cargo.remove(root.appendingPathComponent("your-files/menu.pdf"))
        XCTAssertEqual(inside, ["logo.png"])
        XCTAssertEqual(cargo.removal?.name, "menu.pdf")
        XCTAssertEqual(cargo.news, "I added logo.png. It is in the your-files folder.", "not of one that has gone")
        cargo.undoRemoval()
        XCTAssertEqual(inside, ["logo.png", "menu.pdf"])
        XCTAssertNil(cargo.removal)
        cargo.remove(desk.appendingPathComponent("logo.png"))
        XCTAssertTrue(files.fileExists(atPath: desk.appendingPathComponent("logo.png").path), "only what is on the belt")
    }

    func testTheBeltShowsWhatIsInTheFolder() throws {
        let folder = root.appendingPathComponent("your-files")
        try files.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: folder.appendingPathComponent("from finder.png"))
        cargo.look(in: root)
        XCTAssertEqual(cargo.files.map(\.lastPathComponent), ["from finder.png"])
        XCTAssertNil(cargo.news, "there before, so not news")
        try files.removeItem(at: folder)
        cargo.look(in: root)
        XCTAssertEqual(cargo.files, [])
        cargo.look(in: nil)
        XCTAssertFalse(cargo.canTake)
    }

    func testWhatTheBeltSays() async throws {
        func face(dragged: Int = 0, over: Int? = nil, working: Bool = false) -> StageBeltFace {
            StageBeltFace(cargo, dragged: dragged, isOver: over != nil, overCount: over, isWorking: working, agent: "Claude")
        }
        XCTAssertEqual(face(), .empty)
        XCTAssertEqual(face(dragged: 3), .near)
        XCTAssertEqual(face(dragged: 3, over: 3).spoken, "Let go to add 3 files")
        await add(try file("logo.png"))
        XCTAssertEqual(face(working: true), .files(note: "Claude gets this when it’s done."))
        cargo.wereTold()
        XCTAssertEqual(face(), .files(note: "1 file added. Claude knows."))
        cargo.quiet()
        XCTAssertEqual(face(), .files(note: nil))
        cargo.remove(cargo.files[0])
        XCTAssertEqual(face(), .removed("logo.png"))
        XCTAssertTrue(face().takesTheKeysPlace)
    }
}
