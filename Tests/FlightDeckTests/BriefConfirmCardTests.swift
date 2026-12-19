import AppKit
import GuideKit
import SwiftUI
import XCTest
@testable import FlightDeck

/// The confirm card as the person meets it: real views, driven with the events AppKit would send them.
/// The window is never shown, except in `BriefConfirmCardLiveTests`.
@MainActor
final class BriefCardFixture {
    private let temp: URL
    private let keyboardNavigation: Any?
    /// Whether the windows are ordered in, off the screen.
    private let parked: Bool

    init(parked: Bool) throws {
        self.parked = parked
        temp = FileManager.default.temporaryDirectory.appendingPathComponent("brief-view-\(UUID().uuidString)", isDirectory: true).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        // Tab reaches buttons only with "Keyboard navigation" on, which is when a stray Space is a danger.
        keyboardNavigation = UserDefaults.standard.persistentDomain(forName: ProcessInfo.processInfo.processName)?["AppleKeyboardUIMode"]
        UserDefaults.standard.set(3, forKey: "AppleKeyboardUIMode")
    }

    func tearDown() {
        if let keyboardNavigation { UserDefaults.standard.set(keyboardNavigation, forKey: "AppleKeyboardUIMode") }
        else { UserDefaults.standard.removeObject(forKey: "AppleKeyboardUIMode") }
        try? FileManager.default.removeItem(at: temp)
    }

    /// The queue's card, replaced as the sheet is when the next one comes up.
    struct Host: View {
        @ObservedObject var queue: BriefConfirmQueue
        var body: some View {
            VStack { if let shown = queue.pending { BriefConfirmSheet(queue: queue, shown: shown).id(shown.id) } }
                .frame(width: 560, height: 640, alignment: .top)
        }
    }

    /// Key without activating the test process. Stays where it is put, like `ParkedWindow`.
    final class KeyWindow: NSWindow {
        override var isKeyWindow: Bool { true }
        override var canBecomeKey: Bool { true }
        override func constrainFrameRect(_ frameRect: NSRect, to screen: NSScreen?) -> NSRect { frameRect }
    }

    @MainActor
    final class CardWindow {
        let window = KeyWindow(contentRect: .init(x: -10_000, y: 0, width: 560, height: 640), styleMask: [.titled], backing: .buffered, defer: false)

        init(_ view: some View, parked: Bool) {
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: view)
            window.contentView?.layoutSubtreeIfNeeded()
            if parked { window.orderFrontRegardless() }
            window.becomeKey()
        }

        deinit { MainActor.assumeIsolated { window.orderOut(nil) } }

        func key(_ characters: String, _ code: UInt16, _ flags: NSEvent.ModifierFlags = []) {
            for type in [NSEvent.EventType.keyDown, .keyUp] {
                let event = NSEvent.keyEvent(with: type, location: .zero, modifierFlags: flags, timestamp: ProcessInfo.processInfo.systemUptime,
                                             windowNumber: window.windowNumber, context: nil, characters: characters,
                                             charactersIgnoringModifiers: characters, isARepeat: false, keyCode: code)!
                if type == .keyDown, window.performKeyEquivalent(with: event) { continue }
                window.sendEvent(event)
            }
        }
        func space() { key(" ", 49) }
        func tab() { key("\t", 48) }
        func focusByKeyboard() { key("\r", 36, [.command, .option]) }

        func click(_ point: NSPoint) {
            func event(_ type: NSEvent.EventType) -> NSEvent {
                NSEvent.mouseEvent(with: type, location: point, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                                   windowNumber: window.windowNumber, context: nil, eventNumber: 0, clickCount: 1, pressure: 1)!
            }
            // Tracking a click takes the mouse-up off the queue.
            NSApp.postEvent(event(.leftMouseUp), atStart: true)
            // A window that is not on screen drops clicks, so there the view under this one gets it directly.
            if window.isVisible { window.sendEvent(event(.leftMouseDown)) }
            else { window.contentView?.superview?.hitTest(point)?.mouseDown(with: event(.leftMouseDown)) }
        }
        /// Where the brief's first lines are.
        func clickText() { click(text.map { $0.convert(NSPoint(x: 30, y: 8), to: nil) } ?? NSPoint(x: 60, y: 560)) }

        private func all(_ view: NSView?) -> [NSView] { view.map { [$0] + $0.subviews.flatMap { all($0) } } ?? [] }
        var views: [NSView] { all(window.contentView) }
        var text: NSTextView? { views.lazy.compactMap { $0 as? NSTextView }.first }
        func button(_ name: String) -> NSButton? {
            views.lazy.compactMap { $0 as? NSButton }.first { $0.accessibilityIdentifier() == "brief-confirm-\(name)" }
        }
    }

    func project(_ name: String, brief: String) throws -> GuideProject {
        let project = GuideProject(root: temp.appendingPathComponent(name, isDirectory: true))
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        try write(brief, to: project)
        return project
    }

    func write(_ brief: String, to project: GuideProject) throws { try Data(brief.utf8).write(to: project.briefURL) }
    func isConfirmed(_ project: GuideProject) -> Bool { FileManager.default.fileExists(atPath: project.confirmationURL.path) }
    func until(_ what: String, _ holds: () -> Bool) async {
        let deadline = Date().addingTimeInterval(20)
        while !holds(), Date() < deadline { await wait(0.01) }
        XCTAssertTrue(holds(), what)
    }
    /// The hold is over and the text, which fits, was read.
    func untilReady(_ card: CardWindow) async { await until("Confirm is ready") { card.button("confirm")?.isEnabled == true } }
    /// Clicks in the text and tabs on to Confirm.
    func focusConfirm(_ card: CardWindow) {
        card.clickText(); card.tab(); card.tab()
        XCTAssertTrue(card.window.firstResponder === card.button("confirm"), "\(String(describing: card.window.firstResponder))")
    }
    func wait(_ seconds: Double) async { try? await Task.sleep(for: .seconds(seconds)) }

    func card(_ brief: String, hold: Duration = .milliseconds(50), _ onAnswer: @escaping (Bool) -> Void = { _ in }) -> CardWindow {
        let request = BriefRequest(id: UUID(), project: URL(fileURLWithPath: "/p"), markdown: brief, digest: Brief.digest(of: Data(brief.utf8)))
        return CardWindow(BriefConfirmCard(request: request, hold: hold, onAnswer: { onAnswer($1) }), parked: parked)
    }

    /// The queue's cards, one after another.
    func host(_ queue: BriefConfirmQueue) -> CardWindow { CardWindow(Host(queue: queue), parked: parked) }

    let long = (1...120).map { "- item \($0)" }.joined(separator: "\n")

    // MARK: Keys

    /// The card comes up over a terminal somebody may be typing in, at any moment it is up.
    func checkKeysMeantForTheTerminalAnswerNothing() async {
        for hold in [Duration.seconds(60), .milliseconds(50)] {
            var answers: [Bool] = []
            let card = card("Short.", hold: hold) { answers.append($0) }
            if hold < .seconds(1) { await untilReady(card) } else { await wait(0.2) }
            for (characters, code) in [("\u{1B}", 53), ("\r", 36), ("\t", 48), (" ", 49), ("\t", 48), (" ", 49), ("\t", 48), (" ", 49), ("\r", 36)] as [(String, UInt16)] {
                card.key(characters, code)
            }
            await wait(0.2)
            XCTAssertEqual(answers, [], "hold: \(hold)")
            XCTAssertTrue(card.window.firstResponder === card.window, "\(String(describing: card.window.firstResponder))")
        }
    }

    /// The button keeps the keyboard while the text under it changes.
    func checkSpaceOnConfirmNeverConfirmsTextThatJustChanged() async throws {
        let queue = BriefConfirmQueue(), shop = try project("shop", brief: "free")
        queue.post(project: shop.root, tab: nil, askers: [])
        let card = host(queue)
        await untilReady(card)
        focusConfirm(card)
        try write("500 a month", to: shop)
        card.space()
        for _ in 0..<7 { await wait(0.1); card.space() }
        XCTAssertEqual(queue.pending?.markdown, "500 a month", "shown, and still waiting")
        XCTAssertFalse(isConfirmed(shop))
        await untilReady(card)
        card.space()
        await wait(0.1)
        XCTAssertFalse(isConfirmed(shop), "the keyboard has to be put in the card again")
    }

    func checkSpaceOnConfirmNeverConfirmsTheNextCard() async throws {
        let queue = BriefConfirmQueue(), first = try project("first", brief: "one"), second = try project("second", brief: "two")
        queue.post(project: first.root, tab: nil, askers: [])
        queue.post(project: second.root, tab: nil, askers: [])
        let card = host(queue)
        await untilReady(card)
        focusConfirm(card)
        card.space()
        for _ in 0..<7 { await wait(0.1); card.space() }
        XCTAssertTrue(isConfirmed(first))
        await untilReady(card)
        card.space()
        await wait(0.1)
        XCTAssertEqual(queue.pending?.markdown, "two")
        XCTAssertFalse(isConfirmed(second))
    }
}

@MainActor
final class BriefConfirmCardTests: XCTestCase {
    private var fixture: BriefCardFixture!

    override func setUp() async throws { fixture = try BriefCardFixture(parked: false) }
    override func tearDown() async throws { fixture.tearDown() }

    // MARK: Keys

    func testKeysMeantForTheTerminalAnswerNothing() async { await fixture.checkKeysMeantForTheTerminalAnswerNothing() }
    func testSpaceOnConfirmNeverConfirmsTextThatJustChanged() async throws { try await fixture.checkSpaceOnConfirmNeverConfirmsTextThatJustChanged() }
    func testSpaceOnConfirmNeverConfirmsTheNextCard() async throws { try await fixture.checkSpaceOnConfirmNeverConfirmsTheNextCard() }

    /// For a person who uses no mouse: one chord no terminal is sent moves the keyboard into the card.
    func testTheKeyboardCanBePutInTheCardAndThenAnswers() async {
        for (tabs, answer) in [(1, false), (2, true)] {
            var answers: [Bool] = []
            let card = fixture.card("Short.") { answers.append($0) }
            await fixture.untilReady(card)
            card.focusByKeyboard()
            XCTAssertEqual(answers, [], "the chord answers nothing")
            for _ in 0..<tabs { card.tab() }
            card.space()
            await fixture.until("answered") { !answers.isEmpty }
            XCTAssertEqual(answers, [answer])
        }
        let new = fixture.card("Short.", hold: .seconds(60))
        await fixture.wait(0.2)
        new.focusByKeyboard()
        new.clickText()
        XCTAssertTrue(new.window.firstResponder === new.window, "not while the text is new")
    }

    /// VoiceOver presses a button without the keyboard being anywhere near it.
    func testVoiceOverAnswersOnceTheHoldIsOver() async throws {
        var answers: [Bool] = []
        let new = fixture.card("Short.", hold: .seconds(60)) { answers.append($0) }
        await fixture.wait(0.2)
        for name in ["confirm", "keep-editing"] { _ = new.button(name)?.accessibilityPerformPress() }
        await fixture.wait(0.2)
        XCTAssertEqual(answers, [])

        let card = fixture.card("Short.") { answers.append($0) }
        await fixture.untilReady(card)
        let confirm = try XCTUnwrap(card.button("confirm")), keep = try XCTUnwrap(card.button("keep-editing"))
        XCTAssertTrue(card.window.firstResponder === card.window)
        _ = confirm.accessibilityPerformPress()
        await fixture.until("confirmed") { answers == [true] }
        keep.setAccessibilityFocused(true)
        XCTAssertTrue(card.window.firstResponder === keep, "put there on purpose")
        card.space()
        await fixture.until("kept") { answers == [true, false] }
    }

    // MARK: Reading to the end

    func testConfirmWaitsForTheEndOfTheBrief() async throws {
        var answers: [Bool] = []
        let card = fixture.card(fixture.long) { answers.append($0) }
        await fixture.until("the hold is over") { card.button("keep-editing")?.isEnabled == true }
        await fixture.wait(0.1)
        let confirm = try XCTUnwrap(card.button("confirm")), text = try XCTUnwrap(card.text)
        XCTAssertFalse(confirm.isEnabled)
        XCTAssertNotNil(card.button("more"))
        _ = confirm.accessibilityPerformPress()
        let clip = try XCTUnwrap(text.enclosingScrollView?.contentView)
        clip.scroll(to: NSPoint(x: 0, y: text.frame.height - clip.bounds.height - 60))
        await fixture.wait(0.1)
        XCTAssertFalse(confirm.isEnabled, "not quite")
        clip.scroll(to: NSPoint(x: 0, y: text.frame.height - clip.bounds.height))
        await fixture.untilReady(card)
        XCTAssertNil(card.button("more"))
        clip.scroll(to: .zero)
        await fixture.wait(0.1)
        XCTAssertTrue(confirm.isEnabled, "read is read")
        _ = confirm.accessibilityPerformPress()
        await fixture.until("confirmed once") { answers == [true] }
    }

    /// The way to the end for a person who cannot scroll.
    func testMoreBelowPagesToTheEnd() async throws {
        let card = fixture.card(fixture.long)
        await fixture.until("the hold is over") { card.button("keep-editing")?.isEnabled == true }
        var presses = 0
        while let more = card.button("more"), presses < 50 {
            _ = more.accessibilityPerformPress()
            presses += 1
            await fixture.wait(0.15)
        }
        XCTAssertGreaterThan(presses, 2)
        await fixture.untilReady(card)
    }

    func testABriefThatFitsCountsAsRead() async throws {
        let new = fixture.card("# Cost\nFree.", hold: .seconds(60))
        await fixture.until("read") { new.button("more") == nil }
        XCTAssertFalse(try XCTUnwrap(new.button("confirm")).isEnabled, "the text is new")
        await fixture.untilReady(fixture.card("# Cost\nFree."))
    }

    /// A text nobody has read starts over, whatever was read before it.
    func testChangedTextHasToBeReadAgain() async throws {
        let queue = BriefConfirmQueue(), shop = try fixture.project("shop", brief: "short")
        queue.post(project: shop.root, tab: nil, askers: [])
        let card = fixture.host(queue)
        await fixture.untilReady(card)
        try fixture.write(fixture.long, to: shop)
        _ = card.button("confirm")?.accessibilityPerformPress()
        await fixture.until("the new text is up") { card.text?.string == fixture.long }
        await fixture.until("held") { card.button("keep-editing")?.isEnabled == false }
        await fixture.until("the hold is over") { card.button("keep-editing")?.isEnabled == true }
        XCTAssertFalse(try XCTUnwrap(card.button("confirm")).isEnabled)
        XCTAssertNotNil(card.button("more"))
        XCTAssertFalse(fixture.isConfirmed(shop))
    }

    /// Drawn as one text. Built from a list of styled pieces, 900 items held the main thread for seconds.
    func testALongListIsDrawnAtOnce() {
        // This thread's own time, which other work on the machine does not lengthen.
        func spent() -> Double { Double(clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID)) / 1e9 }
        let started = spent()
        let card = fixture.card((1...900).map { "- item \($0) **of** many" }.joined(separator: "\n"))
        card.window.displayIfNeeded()
        XCTAssertLessThan(spent() - started, 0.5)
    }

    /// AppKit refuses to quit under a sheet, and this one comes up by itself and may stay for hours.
    func testQuittingWorksUnderTheCard() {
        XCTAssertTrue(NSWindow().preventsApplicationTerminationWhenModal)
        XCTAssertFalse(fixture.card("x").window.preventsApplicationTerminationWhenModal)
    }
}
