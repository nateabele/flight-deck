import XCTest

/// The first run of a person who does not write code, from "Do you write code?" to a product on the
/// stage, in the real app with a real claude. Every part of it has tests of its own; this is the only
/// one that has all of them at once.
///
/// **Spends real model turns and makes `~/Products`**, so it is skipped unless `scripts/test-ui-guided-live.sh`
/// runs it, which gives it a Mac nobody has used Flight Deck on and cleans up after it. For the UI-test Mac
/// only (AGENTS.md rule 4), and never looped.
///
/// It reads the stage the way a person does, and says what it sees: every change is a line
/// "GUIDED-LIVE +12.3s …" in the run's log, and each step leaves a screenshot and the terminal's text.
final class GuidedLiveUITests: XCTestCase {
    private static let sentence = "I run a small bakery and want people to order bread for Saturday pickup."
    private static let offScript = "Hang on, is this going to cost me money? My sister says apps are expensive."
    /// Questions answered with a key before the plan has to be whole.
    private static let mostRounds = 7

    /// What the script made: the folder of this run, its preferences, and the real home folder, which the
    /// sandboxed runner does not get from `FileManager`.
    private static let given = ProcessInfo.processInfo.environment
    private static let product = (given["GUIDED_LIVE_HOME"] ?? "") + "/Products/First product"
    private static let confirmation = product + "/.guide/direction.confirmed.json"

    private struct Stopped: Error, CustomStringConvertible { let description: String }

    private var app: XCUIApplication!
    private var start = Date()
    private var shots = 0

    // MARK: The run

    func testAPersonWhoDoesNotCodeGetsFromNoToAProduct() throws {
        let given = Self.given
        guard let root = given["GUIDED_LIVE_ROOT"], let suite = given["GUIDED_LIVE_SUITE"] else {
            throw XCTSkip("run scripts/test-ui-guided-live.sh")
        }
        continueAfterFailure = true
        dismissFlightDeckCrashReports()
        launch(root: root, suite: suite)
        defer { app.terminate() }
        do {
            try welcome()
            try claudeSpeaksFirst()
            try firstAnswer()
            if given["GUIDED_LIVE_SCRIPTED"] == "1" {
                try dropFile()
                try openTheFileAndResize()
                try stop()
            }
            try keyAndOffScript()
            try planIsWhole()
            try approve()
            try productAppears()
        } catch {
            XCTFail("stopped: \(error)")
            shoot("stopped")
        }
    }

    /// ⌘Q did nothing while the question was up, and neither did quitting from the Dock or at a log-out.
    func testTheAppQuitsAtTheWelcomeQuestion() throws {
        guard let root = Self.given["GUIDED_LIVE_ROOT"], let suite = Self.given["GUIDED_LIVE_SUITE"] else {
            throw XCTSkip("run scripts/test-ui-guided-live.sh")
        }
        dismissFlightDeckCrashReports()
        // A folder of its own: the other case needs a first launch too.
        launch(root: root + "/quit", suite: suite)
        defer { app.terminate() }
        XCTAssertTrue(app.buttons["first-run-no"].waitForExistence(timeout: 20))
        app.typeKey("q", modifierFlags: .command)
        XCTAssertTrue(app.wait(for: .notRunning, timeout: 20), "the app refuses to quit while it asks")
    }

    private func welcome() throws {
        let no = app.buttons["first-run-no"]
        guard no.waitForExistence(timeout: 20) else { throw Stopped(description: "the first-run question did not come up") }
        wait(1.5)
        shoot("welcome")
        start = Date()
        no.click()
        note("pressed No")
    }

    /// What claude says in place of an answer when it cannot reach a model as anybody.
    private static let signedOut = ["Please run /login", "Invalid API key"]

    /// Claude's own setup screens come first. Each is answered the way a person would, and named.
    private func claudeSpeaksFirst() throws {
        var answered: [String] = [], refused = false
        let spoke = until(180) { look in
            if look.isTheirs, !look.keys.isEmpty || Self.signedOut.contains(where: look.terminal.contains) { return true }
            // Not before the stage is there: the first tab, behind the question, shows the same screens.
            if look.line != nil, let screen = SetupScreen.read(look.terminal), answered.last != screen.name || look.terminal != self.lastSetup {
                // Read twice: a screen half drawn is answered wrong.
                self.wait(1)
                let again = self.look()
                guard let now = SetupScreen.read(again.terminal), now.name == screen.name else { return false }
                self.note("claude's own screen: \(now.name); stage says \(again.line ?? "nothing")")
                self.shoot("setup-\(now.name)")
                // Only ever the scripted model's own. Any other key on that Mac is somebody's, and theirs to use.
                guard now.name != "api-key" || again.terminal.contains("...scripted") else {
                    refused = true
                    return true
                }
                answered.append(now.name)
                self.lastSetup = again.terminal
                if let yes = again.keys.firstIndex(where: { $0.hasPrefix("Yes") || $0.hasPrefix("Allow") }) {
                    self.note("pressing the stage's key \(again.keys[yes])")
                    self.key(yes).click()
                } else {
                    for key in now.strokes { self.app.typeKey(key, modifierFlags: []); self.wait(0.3) }
                }
                self.wait(1)
            }
            return false
        }
        note("setup screens met: \(answered.isEmpty ? "none" : answered.joined(separator: ", "))")
        shoot("claude-speaks")
        guard !refused else { throw Stopped(description: "claude asks to use an API key that is not the scripted model's") }
        guard spoke else { throw Stopped(description: "claude did not speak first in three minutes") }
        let look = look()
        if Self.signedOut.contains(where: look.terminal.contains) {
            XCTAssertTrue(until(8) { $0.line?.contains("is not signed in") == true && $0.keys.isEmpty }, "the stage does not say that claude is signed out")
            throw Stopped(description: "claude is not signed in on this Mac")
        }
        XCTAssertTrue(look.terminal.contains("What would you like to make?"), "claude's first words were not the question")
        XCTAssertEqual(look.sections.count, 5, "five lines")
        XCTAssertTrue(look.filled.isEmpty, "an empty plan; has \(look.filled)")
        XCTAssertFalse(look.keys.isEmpty)
        XCTAssertNil(look.approve, "nothing to approve yet")
        XCTAssertEqual(tabTitle, "New project")
        XCTAssertEqual(commandLines(in: look.terminal), 0, "claude ran something before it spoke")
    }
    private var lastSetup = ""

    /// Typed, and with no click into the terminal first: a person who was just asked a question types.
    private func firstAnswer() throws {
        guard look().sections.count == 5, look().terminal.contains("What would you like to make?") else {
            throw Stopped(description: "there is no conversation to go on with")
        }
        let before = look()
        app.typeText(Self.sentence)
        if !until(5, { $0.squeezed.contains(Self.squeeze("order bread for Saturday")) }) {
            XCTFail("the terminal did not have the keyboard: typing went nowhere")
            terminal.click()
            app.typeText(Self.sentence)
        }
        wait(1.2)
        shoot("typing")
        let typing = look()
        XCTAssertEqual(typing.line, "Press Return to send yours.")
        app.typeKey(.return, modifierFlags: [])
        try nextTurn(after: before, what: "the first answer")
        let after = look()
        XCTAssertTrue(after.sections.contains { $0.text.lowercased().contains("bread") }, "the plan does not say what they asked for: \(after.sections)")
        XCTAssertFalse(after.filled.isEmpty, "the plan gained nothing from the first answer")
        XCTAssertNotEqual(after.keys, before.keys, "the keys are those of the question before")
        shoot("first-answer")
    }

    /// A real drag, from a Finder window, let go over the panel and not over the belt: anywhere will do.
    private func dropFile() throws {
        let before = look(), finder = XCUIApplication(bundleIdentifier: "com.apple.finder")
        let belt = app.descendants(matching: .any)["guide-stage-belt"].firstMatch
        guard belt.waitForExistence(timeout: 5) else { throw Stopped(description: "there is no belt") }
        XCTAssertEqual(belt.label, "No files added yet")
        // On "Your turn", under the belt. Finder opens each window lower than the last, and over the plan.
        let target = belt.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 1)).withOffset(CGVector(dx: 0, dy: 34)), place = target.screenPoint
        finder.activate()
        let window = finder.windows["fd-drop-files"].firstMatch
        guard window.waitForExistence(timeout: 10) else { throw Stopped(description: "Finder does not show the file") }
        // By name and kind: Finder takes half a minute over a predicate on everything in its window.
        let places = [window.images, window.textFields, window.staticTexts, window.cells, window.groups].map { $0["logo.png"].firstMatch }
        guard let file = places.first(where: \.exists) else { throw Stopped(description: "no file in the window: \(window.debugDescription.prefix(6000))") }
        note("Finder \(window.frame), file \(file.frame), let go at \(place)")
        guard !window.frame.contains(place) else { throw Stopped(description: "Finder's window is over the panel") }
        // The drag holds this thread, so the pictures of it are taken from another.
        let pictures = DragPictures()
        pictures.start()
        file.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
            .press(forDuration: 0.8, thenDragTo: target, withVelocity: 350, thenHoldForDuration: 2)
        for (at, picture) in pictures.stop().enumerated() { attach(XCTAttachment(screenshot: picture), String(format: "drag-%02d", at)) }
        // Its folder goes with the run, and the window would stay behind on somebody's desktop.
        window.buttons[XCUIIdentifierCloseWindow].click()
        let copy = Self.product + "/your-files/logo.png"
        XCTAssertTrue(until(8) { _ in FileManager.default.fileExists(atPath: copy) }, "the file did not get to \(copy)")
        app.activate()
        XCTAssertTrue(until(10) { $0.squeezed.contains(Self.squeeze("I added logo.png")) }, "claude was not told")
        try nextTurnAlreadyOn(before, what: "the file")
        XCTAssertEqual(belt.label, "1 file added. Claude knows.")
        shoot("file-on-the-belt")
    }

    private func openTheFileAndResize() throws {
        let belt = app.descendants(matching: .any)["guide-stage-belt"].firstMatch, edge = app.descendants(matching: .any)["guide-stage-edge"].firstMatch
        app.descendants(matching: .any)["guide-stage-file"].firstMatch.click()
        let outside = app.buttons["guide-stage-open-outside"]
        XCTAssertTrue(outside.waitForExistence(timeout: 5), "a file on the belt did not open in the panel")
        note("the button says \(outside.label)")
        XCTAssertTrue(outside.label.hasPrefix("Open in "), outside.label)
        guard edge.exists else { throw Stopped(description: "no edge to drag") }
        let before = belt.frame.width, grip = edge.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        grip.press(forDuration: 0.2, thenDragTo: grip.withOffset(CGVector(dx: -120, dy: 0)), withVelocity: 400, thenHoldForDuration: 0.2)
        wait(0.6)
        let wide = belt.frame.width
        note("panel \(before) -> \(wide)")
        XCTAssertEqual(wide, before + 120, accuracy: 14)
        shoot("wider-with-a-file")
        edge.doubleTap()
        wait(0.6)
        XCTAssertEqual(belt.frame.width, before, accuracy: 1, "a double-click is the usual width")
        app.buttons["Back"].firstMatch.click()
        XCTAssertTrue(until(5) { $0.sections.count == 5 }, "Back did not go to the plan")
        terminal.click()
    }

    /// Flight Deck sends this one by itself, so its start may have been missed.
    private func nextTurnAlreadyOn(_ before: Look, what: String) throws {
        guard until(60, { $0.isTheirs && !$0.keys.isEmpty && $0.squeezed.contains(Self.squeeze("logo at the top")) }) else {
            throw Stopped(description: "no answer to \(what)")
        }
        wait(1)
    }

    private func stop() throws {
        app.typeText("Compare every bakery in the country first.")
        wait(0.8)
        app.typeKey(.return, modifierFlags: [])
        let button = app.buttons["guide-stage-stop"]
        guard button.waitForExistence(timeout: 10), until(10, { _ in button.isEnabled }) else { throw Stopped(description: "nothing to stop it with") }
        wait(2)
        shoot("before-stop")
        let pressed = Date()
        button.click()
        guard until(15, { $0.line?.hasPrefix("Stopped") == true }) else { throw Stopped(description: "claude did not stop") }
        // It had not said a word yet, so claude gives the message back. A person who wants to go on clears it.
        if until(3, { $0.line?.contains("Your words are back") == true }) {
            note("claude gave the words back")
            shoot("words-are-back")
            app.typeKey("u", modifierFlags: .control)
        }
        guard until(8, { $0.line?.hasPrefix("Stopped") == true && !$0.keys.isEmpty }) else { throw Stopped(description: "no keys after the stop") }
        note(String(format: "stopped after %.1f s", Date().timeIntervalSince(pressed)))
        shoot("stopped-by-the-person")
        let look = look()
        XCTAssertEqual(look.keys.first?.hasPrefix("Carry on"), true, "\(look.keys)")
        try pressFirstKey(look)
        guard until(60, { $0.isTheirs && $0.squeezed.contains(Self.squeeze("Back to it")) && $0.keys.count == 3 }) else { throw Stopped(description: "claude did not carry on") }
        wait(1)
        shoot("carried-on")
    }

    private func keyAndOffScript() throws {
        var before = look()
        guard before.approve == nil else { return }
        try pressFirstKey(before)
        try nextTurn(after: before, what: "a key")
        shoot("key-answer")
        before = look()
        app.typeText(Self.offScript)
        wait(1)
        app.typeKey(.return, modifierFlags: [])
        try nextTurn(after: before, what: "something else")
        XCTAssertFalse(look().keys.isEmpty, "no keys after something else")
        shoot("off-script-answer")
    }

    private func planIsWhole() throws {
        var rounds = 0
        while look().approve == nil {
            rounds += 1
            guard rounds <= Self.mostRounds else { throw Stopped(description: "claude keeps asking") }
            let before = look()
            try pressFirstKey(before)
            try nextTurn(after: before, what: "key in round \(rounds)")
            shoot("round-\(rounds)")
        }
        note("the plan is whole after \(rounds) more")
        XCTAssertEqual(tabTitle, "Saturday Bread", "the tab does not have the plan's name")
        for part in look().sections { note("plan \(part.id): \(part.text)") }
    }

    private func approve() throws {
        XCTAssertEqual(firstSeenApprove, false, "\"Looks right\" could be pressed the moment it came up (nil: not seen coming up)")
        let button = app.buttons["guide-stage-approve"]
        let more = app.buttons["guide-stage-more"]
        for _ in 0..<6 where !button.isEnabled && more.exists { more.click(); wait(1) }
        guard until(8, { $0.approve == true }) else { throw Stopped(description: "\"Looks right\" never came on") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.confirmation), "approved before anyone pressed")
        shoot("ready")
        button.click()
        note("pressed Looks right")
        let saved = until(5) { _ in FileManager.default.fileExists(atPath: Self.confirmation) }
        XCTAssertTrue(saved, ".guide/direction.confirmed.json was not written")
        if until(45, { look in ["is working", "is building"].contains { look.line?.contains($0) == true } }) {
            note("claude heard the approval")
        } else { XCTFail("claude did not go on by itself after the approval") }
        shoot("approved")
    }

    /// Claude builds without another question. A dialog here is one this person cannot judge.
    private func productAppears() throws {
        var dialogs = 0, shotAt = Date()
        let shown = until(900) { look in
            if look.hasProduct { return true }
            if Date().timeIntervalSince(shotAt) > 90 { self.shoot("building"); shotAt = Date() }
            if look.lamp == .asking, dialogs < 6 {
                dialogs += 1
                XCTFail("a dialog while claude builds: \(look.line ?? "") \(look.keys)")
                self.shoot("dialog-while-building")
                if look.keys.isEmpty { self.app.typeKey(.return, modifierFlags: []) } else { self.key(0).click() }
                self.wait(3)
            }
            return false
        }
        shoot(shown ? "product" : "no-product")
        guard shown else { throw Stopped(description: "no product in fifteen minutes") }
        _ = until(240) { $0.isTheirs && !$0.keys.isEmpty }
        wait(2)
        shoot("product-your-turn")
    }

    // MARK: Doing what a person does

    private func key(_ index: Int) -> XCUIElement { app.buttons["guide-stage-key-\(index)"] }

    private func pressFirstKey(_ look: Look) throws {
        guard let label = look.keys.first else { throw Stopped(description: "no key to press") }
        wait(0.6)
        note("pressing \(label)")
        key(0).click()
        if until(6, { $0.keys.isEmpty }) { note("the keys went") } else { XCTFail("the keys stayed after one was pressed") }
        shoot("pressed")
    }

    /// Until claude has answered and it is the person's turn again.
    private func nextTurn(after before: Look, what: String) throws {
        let sent = Date()
        guard until(8, { !$0.isTheirs || $0.keys.isEmpty }) else { throw Stopped(description: "\(what) was not sent") }
        var dialogs = 0
        let answered = until(240) { look in
            if look.lamp == .asking, dialogs < 3 {
                dialogs += 1
                XCTFail("a dialog after \(what): \(look.line ?? "") \(look.keys)")
                self.shoot("dialog")
                if look.keys.isEmpty { self.app.typeKey(.return, modifierFlags: []) } else { self.key(0).click() }
                self.wait(2)
            }
            return look.isTheirs && (!look.keys.isEmpty || look.approve != nil)
        }
        note(String(format: "answered %@ in %.0f s", what, Date().timeIntervalSince(sent)))
        let shown = commandLines(in: look().terminal)
        note("terminal lines of this turn besides what claude says: \(shown)")
        XCTAssertLessThanOrEqual(shown, 4, "too much machinery for somebody who has never seen a terminal")
        // The plan may be read a beat after the turn ends.
        wait(1.5)
        guard answered else { throw Stopped(description: "no answer to \(what)") }
    }

    // MARK: Seeing what a person sees

    private var tabTitle: String {
        let title = app.staticTexts.matching(identifier: "session-row-title").firstMatch
        return (title.value as? String).flatMap { $0.isEmpty ? nil : $0 } ?? title.label
    }

    /// The lines of commands and of what they print since the last message. A block starts with the tool's
    /// name, as in "Bash(", and ends at an empty line.
    private func commandLines(in terminal: String) -> Int {
        let lines = terminal.components(separatedBy: "\n")
        let prompts = lines.indices.filter { lines[$0].hasPrefix("❯ ") && lines[$0].trimmingCharacters(in: .whitespaces).count > 2 }
        var count = 0, isInside = false
        for line in lines[((prompts.last ?? -1) + 1)...] {
            if line.trimmingCharacters(in: .whitespaces).isEmpty { isInside = false }
            if line.range(of: #"^\S (Bash|Write|Edit|Update|Read)\("#, options: .regularExpression) != nil { isInside = true }
            if isInside { count += 1 }
        }
        return count
    }

    private struct Look: Equatable {
        enum Lamp { case theirs, working, asking }
        /// Whose turn it is, with the line under it.
        var line: String?
        var keys: [String] = []
        /// In order: which part, and what it says.
        var sections: [Part] = []
        /// Whether the approve button is on; nil when there is none.
        var approve: Bool?
        var hasProduct = false
        var isFolded = false
        var other: [String] = []
        var terminal = ""

        struct Part: Equatable { let id: String, text: String }

        var isTheirs: Bool { lamp == .theirs }
        var lamp: Lamp {
            guard let line else { return .working }
            if line.contains("asking you") || line.contains("needs an answer") { return .asking }
            return ["Your turn", "Does the plan look right?", "The plan changed", "Try it, then say", "Claude is not signed in", "Claude could not answer", "Stopped"].contains { line.hasPrefix($0) } ? .theirs : .working
        }
        var filled: [String] { sections.filter { $0.text != "Nothing yet" }.map(\.id) }
        var squeezed: String { GuidedLiveUITests.squeeze(terminal) }
        /// What is worth a line in the log when it changes.
        var summary: String {
            "\(line ?? "no stage") | keys \(keys) | plan \(filled) | approve \(approve.map(String.init) ?? "-")"
                + (hasProduct ? " | product" : "") + (isFolded ? " | folded" : "") + (other.isEmpty ? "" : " | \(other)")
        }
    }

    /// Without what a narrow terminal breaks lines with.
    private static func squeeze(_ text: String) -> String { String(text.filter { !$0.isWhitespace }) }

    private var lastSummary = ""
    private var firstSeenApprove: Bool?

    /// One snapshot of the window, so that everything in it is of the same moment.
    private func look() -> Look {
        var look = Look()
        guard let tree = try? app.windows.firstMatch.snapshot() else { return look }
        func walk(_ node: XCUIElementSnapshot) {
            let id = node.identifier
            if id == "guide-stage-turn" {
                look.line = node.label
            } else if id.hasPrefix("guide-stage-key-"), node.elementType == .button {
                look.keys.append(node.label)
            } else if id.hasPrefix("guide-stage-section-") {
                let part = String(id.dropFirst("guide-stage-section-".count))
                let text = node.label.split(separator: ".", maxSplits: 1).last.map { $0.trimmingCharacters(in: .whitespaces) } ?? ""
                if !look.sections.contains(where: { $0.id == part }) { look.sections.append(.init(id: part, text: text)) }
            } else if id == "guide-stage-approve" {
                look.approve = node.isEnabled
            } else if id == "guide-stage-strip" {
                look.isFolded = true
                if node.label.contains("is running") { look.hasProduct = true }
            } else if id == "brief-confirm-sheet" {
                look.other.append("the brief card is up")
            }
            if node.elementType == .webView { look.hasProduct = true }
            node.children.forEach(walk)
        }
        walk(tree)
        // Not from the snapshot, which cuts a value off after 512 characters.
        look.terminal = terminal.value as? String ?? ""
        if let approve = look.approve, firstSeenApprove == nil { firstSeenApprove = approve }
        if look.summary != lastSummary { lastSummary = look.summary; note(look.summary) }
        return look
    }

    private var terminal: XCUIElement { app.textViews.firstMatch }

    @discardableResult
    private func until(_ seconds: TimeInterval, _ condition: (Look) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            let look = look()
            if condition(look) { return true }
            wait(0.15)
        } while Date() < deadline
        return false
    }

    private func wait(_ seconds: TimeInterval) { RunLoop.current.run(until: Date().addingTimeInterval(seconds)) }

    private func note(_ text: String) {
        print(String(format: "GUIDED-LIVE +%.1fs ", Date().timeIntervalSince(start)) + text.replacingOccurrences(of: "\n", with: " / "))
    }

    private func shoot(_ name: String) {
        shots += 1
        let name = String(format: "%02d-%@", shots, name)
        note("shot \(name)")
        attach(XCTAttachment(screenshot: app.windows.firstMatch.screenshot()), name)
        attach(XCTAttachment(string: look().terminal), name + ".terminal")
    }

    private func attach(_ attachment: XCTAttachment, _ name: String) {
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func launch(root: String, suite: String) {
        app = XCUIApplication()
        app.launchArguments += [
            "-ApplePersistenceIgnoreState", "YES",
            "-FlightDeckStateDir", root + "/state",
            "-FlightDeckPreferencesSuite", suite,
            "-FlightDeckOfferFirstRun", "YES",
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15), "no window appeared")
    }
}

/// The whole screen twice a second, for as long as something holds the test's own thread.
private final class DragPictures: @unchecked Sendable {
    private let lock = NSLock()
    private var taken: [XCUIScreenshot] = [], isOn = true

    func start() {
        Thread.detachNewThread { [self] in
            while lock.withLock({ isOn }) {
                let picture = XCUIScreen.main.screenshot()
                lock.withLock { taken.append(picture) }
                Thread.sleep(forTimeInterval: 0.5)
            }
        }
    }

    func stop() -> [XCUIScreenshot] { lock.withLock { isOn = false; return taken } }
}

/// A question claude asks before its first conversation, read off the terminal, and the keys a person
/// who wants to get on presses.
private struct SetupScreen {
    let name: String
    let strokes: [XCUIKeyboardKey]

    static func read(_ terminal: String) -> SetupScreen? {
        let screen = terminal.split(separator: "\n", omittingEmptySubsequences: false).suffix(60).joined(separator: "\n")
        func has(_ words: String) -> Bool { screen.contains(words) }
        if has("Yes, I trust this folder") { return SetupScreen(name: "trust", strokes: choose("Yes, I trust", in: screen)) }
        if has("Do you want to use this API key") { return SetupScreen(name: "api-key", strokes: choose("Yes", in: screen)) }
        if has("Select login method") { return SetupScreen(name: "login", strokes: []) }
        if has("Security notes") { return SetupScreen(name: "security-notes", strokes: [.return]) }
        if has("Choose the text style") { return SetupScreen(name: "theme", strokes: [.return]) }
        if has("recommended settings"), has("terminal") { return SetupScreen(name: "terminal-setup", strokes: [.return]) }
        if has("Enter to confirm") { return SetupScreen(name: "unknown", strokes: [.return]) }
        return nil
    }

    /// From the line the pointer is on to the one that says `answer`, with a number before it or without.
    private static func choose(_ answer: String, in screen: String) -> [XCUIKeyboardKey] {
        let lines = screen.split(separator: "\n").map(String.init)
        func says(_ line: String) -> Bool { line.drop { !$0.isLetter }.hasPrefix(answer) }
        guard let to = lines.lastIndex(where: says), let from = lines.lastIndex(where: { $0.contains("❯") }) else { return [.return] }
        return Array(repeating: to > from ? XCUIKeyboardKey.downArrow : .upArrow, count: abs(to - from)) + [.return]
    }
}
