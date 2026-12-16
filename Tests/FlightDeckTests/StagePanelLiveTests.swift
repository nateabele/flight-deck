import AppKit
import Network
import SwiftUI
import XCTest
@testable import FlightDeck

/// The stage in a window: the keyboard, reading to the end, and the product's page.
@MainActor
final class StagePanelLiveTests: XCTestCase {
    private var window: NSWindow!

    private func show(_ view: some View, size: CGSize = CGSize(width: 430, height: 800)) {
        let window = ParkedWindow(contentRect: CGRect(x: -10_000, y: -10_000, width: size.width, height: size.height),
                                  styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = NSHostingView(rootView: view.frame(width: size.width, height: size.height))
        window.orderFrontRegardless()
        self.window = window
        wait(0.3)
    }

    override func tearDown() async throws {
        window?.contentView = nil
        window?.close()
        window = nil
    }

    private func wait(_ seconds: Double, until done: () -> Bool = { false }) {
        let end = Date().addingTimeInterval(seconds)
        while Date() < end, !done() { RunLoop.main.run(until: Date().addingTimeInterval(0.02)) }
    }

    private func press(_ key: UInt16, _ characters: String) {
        let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                     windowNumber: window.windowNumber, context: nil, characters: characters,
                                     charactersIgnoringModifiers: characters, isARepeat: false, keyCode: key)!
        window.firstResponder?.keyDown(with: event)
        wait(0.1)
    }

    /// With the folded stage the first thing the keyboard is on is the way into the plan.
    func testTheKeyboardComesInDoesSomethingAndGoesBack() {
        var opened: [Bool] = [], left = 0
        show(StagePanel(stage: PreviewStage.make(.ready), form: .folded(console: 174, isOpen: false), browser: StageBrowser(),
                        openPlan: { opened.append($0) }, leave: { left += 1 }), size: CGSize(width: 760, height: 174))
        press(36, "\r")
        XCTAssertEqual(opened, [], "it has not been asked for, so a Return meant for the terminal does nothing")
        NotificationCenter.default.post(name: .flightDeckStageKeyboard, object: nil)
        wait(0.3)
        press(36, "\r")
        XCTAssertEqual(opened, [true])
        press(53, "\u{1B}")
        XCTAssertEqual(left, 1)
    }

    func testAPlanThatFitsHasBeenReadAfterASecond() throws {
        let stage = PreviewStage.make(.ready), reading = try XCTUnwrap(stage.reading)
        show(StagePanel(stage: stage, browser: StageBrowser()))
        XCTAssertFalse(reading.canConfirm, "it has only just come up")
        wait(3) { reading.canConfirm }
        XCTAssertTrue(reading.canConfirm)
    }

    /// The same plan in a panel too low for it: nobody has seen its end.
    func testAPlanThatDoesNotFitHasNot() throws {
        let stage = PreviewStage.make(.ready), reading = try XCTUnwrap(stage.reading)
        show(StagePanel(stage: stage, browser: StageBrowser()), size: CGSize(width: 430, height: 420))
        wait(1.6)
        XCTAssertFalse(reading.isRead)
        let scroll = try XCTUnwrap(scrollView(in: window.contentView!))
        scroll.contentView.scroll(to: NSPoint(x: 0, y: scroll.documentView!.frame.height - scroll.contentView.bounds.height))
        scroll.reflectScrolledClipView(scroll.contentView)
        wait(3) { reading.canConfirm }
        XCTAssertTrue(reading.canConfirm)
    }

    /// Folded, the plan is not on screen at all.
    func testTheFoldedStageReadsNothing() throws {
        let stage = PreviewStage.make(.ready), reading = try XCTUnwrap(stage.reading)
        show(StagePanel(stage: stage, form: .folded(console: 174, isOpen: false), browser: StageBrowser()), size: CGSize(width: 760, height: 174))
        wait(1.6)
        XCTAssertTrue(reading.isHeld)
        XCTAssertFalse(reading.isRead)
    }

    // MARK: Off the screen and back

    private final class Place: ObservableObject {
        @Published var stage: GuideStage?
        @Published var form = StagePanel.Form.beside
        init(_ stage: GuideStage) { self.stage = stage }
    }
    private struct Placed: View {
        @ObservedObject var place: Place
        let browser: StageBrowser
        var body: some View {
            if let stage = place.stage { StagePanel(stage: stage, form: place.form, browser: browser).id(stage.tab) }
        }
    }

    /// `leave` takes the plan from the screen and `back` returns it. Each time it has to be up for its second
    /// again, or a click meant for what was there in between would approve it.
    private func assertHeldAgain(_ leave: (Place) -> Void, _ back: (Place) -> Void, line: UInt = #line) throws {
        let stage = PreviewStage.make(.ready), reading = try XCTUnwrap(stage.reading), place = Place(stage)
        show(Placed(place: place, browser: StageBrowser(retryEvery: .seconds(60))))
        wait(4) { reading.canConfirm }
        XCTAssertTrue(reading.canConfirm, line: line)
        leave(place)
        wait(0.4)
        XCTAssertFalse(reading.canConfirm, "off the screen", line: line)
        wait(1.2)
        XCTAssertFalse(reading.canConfirm, "and for as long as it is", line: line)
        back(place)
        wait(0.3)
        XCTAssertFalse(reading.canConfirm, "it has only just come back", line: line)
        wait(4) { reading.canConfirm }
        XCTAssertTrue(reading.canConfirm, line: line)
    }

    func testAPlanThatWasFoldedIsHeldAgain() throws {
        try assertHeldAgain({ $0.form = .folded(console: 174, isOpen: false) }, { $0.form = .folded(console: 174, isOpen: true) })
    }

    func testAPlanThatWasHiddenIsHeldAgain() throws {
        var stage: GuideStage?
        try assertHeldAgain({ stage = $0.stage; $0.stage = nil }, { $0.stage = stage })
    }

    func testAPlanBehindAnotherTabIsHeldAgain() throws {
        var stage: GuideStage?
        try assertHeldAgain({ stage = $0.stage; $0.stage = PreviewStage.make(.question) }, { $0.stage = stage })
    }

    /// By keyboard, since the choice between the two is the panel's own. It comes in on "Looks right", one
    /// step after the button that swaps them, and stays on that button.
    func testAPlanBehindTheProductIsHeldAgain() throws {
        try assertHeldAgain({ place in
            place.stage?.receive(.show(URL(string: "http://localhost:9")!))
            wait(0.2)
            NotificationCenter.default.post(name: .flightDeckStageKeyboard, object: nil)
            wait(0.2)
            press(126, "\u{F700}")
            press(36, "\r")
        }, { _ in press(36, "\r") })
    }

    private func scrollView(in view: NSView) -> NSScrollView? {
        (view as? NSScrollView) ?? view.subviews.lazy.compactMap { self.scrollView(in: $0) }.first
    }

    // MARK: The terminal beside it

    /// Stands in for the terminal, and counts the sizes it is given.
    private final class Terminal: NSView {
        static var made = 0
        static var sizes: [CGSize] = []
        override func setFrameSize(_ newSize: NSSize) {
            super.setFrameSize(newSize)
            if newSize.width > 0, newSize != Self.sizes.last { Self.sizes.append(newSize) }
        }
    }
    private struct TerminalView: NSViewRepresentable {
        func makeNSView(context: Context) -> Terminal { Terminal.made += 1; return Terminal() }
        func updateNSView(_ view: Terminal, context: Context) {}
    }
    private final class Window: ObservableObject {
        @Published var stage: UUID?
        @Published var isOpen = false
    }
    private struct Split: View {
        @ObservedObject var window: Window
        var body: some View {
            StageSplit(cell: 8, scale: 1, isOpen: window.isOpen) {
                TerminalView()
                if window.stage != nil { Color.red }
            }
            .stageArrives(window.stage)
        }
    }

    private func split(width: CGFloat) -> Window {
        Terminal.made = 0
        Terminal.sizes = []
        let window = Window()
        show(Split(window: window), size: CGSize(width: width, height: 700))
        return window
    }

    /// Each size is a reflow of the whole grid, and a second terminal view a surface moved to a new parent.
    func testTheTerminalIsResizedOnceWhenTheStageComesAndGoes() {
        let window = split(width: 1200)
        XCTAssertEqual(Terminal.sizes, [CGSize(width: 1200, height: 700)], "without a stage it has the whole window")
        withAnimation(.linear(duration: 0.3)) { window.stage = UUID() }
        wait(0.6)
        XCTAssertEqual(Terminal.sizes.dropFirst(), [CGSize(width: 720, height: 700)])
        window.stage = nil
        wait(0.3)
        XCTAssertEqual(Terminal.sizes.dropFirst(2), [CGSize(width: 1200, height: 700)])
        XCTAssertEqual(Terminal.made, 1)
    }

    func testTheFoldedPlanOpensWithoutTouchingTheTerminal() {
        let window = split(width: 760)
        window.stage = UUID()
        wait(0.3)
        let sizes = Terminal.sizes
        XCTAssertEqual(sizes.last, CGSize(width: 760, height: 700 - StageArrangement.foldedHeight(1)))
        withAnimation { window.isOpen = true }
        wait(0.5)
        XCTAssertEqual(Terminal.sizes, sizes)
    }

    // MARK: The page

    /// A server on this machine that answers every request with `page`.
    private func serve(_ page: String, on port: NWEndpoint.Port = .any) throws -> NWListener {
        let listener = try NWListener(using: .tcp, on: port)
        listener.newConnectionHandler = { connection in
            connection.start(queue: .main)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { _, _, _, _ in
                let body = Data(page.utf8)
                let head = "HTTP/1.1 200 OK\r\nContent-Type: text/html\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
                connection.send(content: Data(head.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
            }
        }
        listener.start(queue: .main)
        wait(5) { listener.port.map { $0 != .any && $0.rawValue != 0 } ?? false }
        return listener
    }

    func testAPageThatWalksOffIsKeptAndThePersonIsAsked() throws {
        let server = try serve("<script>location.href = 'https://example.com/'</script>hello")
        defer { server.cancel() }
        let browser = StageBrowser(openExternally: { _ in XCTFail("nobody clicked") })
        browser.show(URL(string: "http://localhost:\(server.port!.rawValue)/")!)
        wait(10) { browser.leaving != nil }
        XCTAssertEqual(browser.leaving?.host(), "example.com")
        XCTAssertEqual(browser.view.url?.host(), "localhost")
        XCTAssertEqual(browser.state, .shown)
    }

    /// What a script can do to look like a person: click its own link, or open a window.
    func testAScriptsClickOpensNoBrowser() throws {
        let server = try serve("<a id=a href='https://example.com/'>x</a><script>a.click(); window.open('https://example.org/')</script>")
        defer { server.cancel() }
        let browser = StageBrowser(openExternally: { _ in XCTFail("nobody clicked") })
        browser.show(URL(string: "http://localhost:\(server.port!.rawValue)/")!)
        wait(10) { browser.leaving != nil }
        wait(0.5)
        XCTAssertNotNil(browser.leaving)
    }

    /// The agent says "show" before its server listens, which is the usual order.
    func testItSaysNothingAnswersAndThenShowsThePage() throws {
        let first = try serve("x"), port = first.port!
        first.cancel()
        wait(0.3)
        let browser = StageBrowser(retryEvery: .milliseconds(200))
        browser.show(URL(string: "http://localhost:\(port.rawValue)/")!)
        wait(10) { browser.state == .noAnswer }
        XCTAssertEqual(browser.state, .noAnswer)
        let server = try serve("ready", on: port)
        defer { server.cancel() }
        wait(10) { browser.state == .shown }
        XCTAssertEqual(browser.state, .shown)
    }
}
