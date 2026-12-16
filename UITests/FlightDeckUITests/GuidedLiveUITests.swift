import XCTest

/// The first run of a person who does not write code, from "Do you write code?" to a product on the
/// stage, in the real app with a real claude. Every part of it has tests of its own; this is the only
/// one that has all of them at once.
///
/// **Spends real model turns and makes `~/Products`**, so it is skipped unless asked for, and it is for
/// the UI-test Mac only (AGENTS.md rule 4). Never loop it:
///
///     TEST_RUNNER_FLIGHTDECK_GUIDED_LIVE=1 FD_UITEST_ONLY=FlightDeckUITests/GuidedLiveUITests ./scripts/smoke-remote.sh
///
/// It reads the stage the way a person does, and says what it sees: every change is a line
/// "GUIDED-LIVE +12.3s …" in the run's log, and each step leaves a screenshot and the terminal's text.
/// Nothing of that Mac's own is used but claude's API key: the state, the preferences and the claude
/// profile are new, so claude asks here what it asks a person on their first day.
final class GuidedLiveUITests: XCTestCase {
    private static let sentence = "I run a small bakery and want people to order bread for Saturday pickup."
    private static let offScript = "Hang on, is this going to cost me money? My sister says apps are expensive."
    /// Questions answered with a key before the plan has to be whole.
    private static let mostRounds = 7

    /// Short: the app's control socket is in here, and a socket's path holds 103 bytes. The runner's own
    /// temporary folder took it past that.
    private static let root = URL(fileURLWithPath: "/tmp/fd-guided-live", isDirectory: true)
    private static let claudeHome = root.appendingPathComponent("claude-home", isDirectory: true)
    private static let suite = "dev.flightdeck.guided-live"
    private static let home = FileManager.default.homeDirectoryForCurrentUser
    private static let products = home.appendingPathComponent("Products", isDirectory: true)
    private static let product = products.appendingPathComponent("First product", isDirectory: true)
    private static let confirmation = product.appendingPathComponent(".guide/direction.confirmed.json")

    private struct Stopped: Error, CustomStringConvertible { let description: String }

    private var app: XCUIApplication!
    private var start = Date()
    private var shots = 0
    private var madeProducts = false

    // MARK: The run

    func testAPersonWhoDoesNotCodeGetsFromNoToAProduct() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["FLIGHTDECK_GUIDED_LIVE"] == "1",
                          "spends real model turns; set TEST_RUNNER_FLIGHTDECK_GUIDED_LIVE=1 and run it on the UI-test Mac")
        continueAfterFailure = true
        // Never in a folder somebody keeps products in.
        guard !FileManager.default.fileExists(atPath: Self.products.path) else { throw Stopped(description: "~/Products is already there") }
        madeProducts = true
        dismissFlightDeckCrashReports()
        try prepare()
        launch()
        defer { finish() }
        do {
            try welcome()
            try claudeSpeaksFirst()
            try firstAnswer()
            try keyAndOffScript()
            try planIsWhole()
            try approve()
            try productAppears()
        } catch {
            XCTFail("stopped: \(error)")
            shoot("stopped")
        }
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

    /// Claude's own setup screens come first. Each is answered the way a person would, and named.
    private func claudeSpeaksFirst() throws {
        var answered: [String] = []
        let spoke = until(180) { look in
            if look.isTheirs, !look.keys.isEmpty { return true }
            if let screen = SetupScreen.read(look.terminal), answered.last != screen.name || look.terminal != self.lastSetup {
                // Read twice: a screen half drawn is answered wrong.
                self.wait(1)
                let again = self.look()
                guard let now = SetupScreen.read(again.terminal), now.name == screen.name else { return false }
                self.note("claude's own screen: \(now.name); stage says \(again.line ?? "nothing")")
                self.shoot("setup-\(now.name)")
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
        guard spoke else { throw Stopped(description: "claude did not speak first in three minutes") }
        let look = look()
        XCTAssertTrue(look.terminal.contains("What would you like to make?"), "claude's first words were not the question")
        XCTAssertEqual(look.sections.count, 5, "five lines")
        XCTAssertTrue(look.filled.isEmpty, "an empty plan; has \(look.filled)")
        XCTAssertFalse(look.keys.isEmpty)
        XCTAssertNil(look.approve, "nothing to approve yet")
    }
    private var lastSetup = ""

    /// Typed, and with no click into the terminal first: a person who was just asked a question types.
    private func firstAnswer() throws {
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
        XCTAssertFalse(after.filled.isEmpty, "the plan gained nothing from the first answer")
        XCTAssertNotEqual(after.keys, before.keys, "the keys are those of the question before")
        shoot("first-answer")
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
        for part in look().sections { note("plan \(part.id): \(part.text)") }
    }

    private func approve() throws {
        XCTAssertEqual(firstSeenApprove, false, "\"Looks right\" could be pressed the moment it came up (nil: not seen coming up)")
        let button = app.buttons["guide-stage-approve"]
        let more = app.buttons["guide-stage-more"]
        for _ in 0..<6 where !button.isEnabled && more.exists { more.click(); wait(1) }
        guard until(8, { $0.approve == true }) else { throw Stopped(description: "\"Looks right\" never came on") }
        XCTAssertFalse(FileManager.default.fileExists(atPath: Self.confirmation.path), "approved before anyone pressed")
        shoot("ready")
        button.click()
        note("pressed Looks right")
        let saved = until(5) { _ in FileManager.default.fileExists(atPath: Self.confirmation.path) }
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
        // The plan may be read a beat after the turn ends.
        wait(1.5)
        guard answered else { throw Stopped(description: "no answer to \(what)") }
    }

    // MARK: Seeing what a person sees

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
            return ["Your turn", "Does the plan look right?", "The plan changed", "Try it, then say"].contains { line.hasPrefix($0) } ? .theirs : .working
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
                let text = node.elementType == .button ? "Nothing yet" : (node.value as? String ?? node.label)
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
            if node.elementType == .textView, let text = node.value as? String, text.count > look.terminal.count { look.terminal = text }
            node.children.forEach(walk)
        }
        walk(tree)
        if let approve = look.approve, firstSeenApprove == nil { firstSeenApprove = approve }
        if look.summary != lastSummary { lastSummary = look.summary; note(look.summary) }
        return look
    }

    private var terminal: XCUIElement { app.textViews.firstMatch }

    @discardableResult
    private func until(_ seconds: TimeInterval, _ condition: (Look) -> Bool) -> Bool {
        let deadline = Date().addingTimeInterval(seconds)
        repeat {
            if condition(look()) { return true }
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

    // MARK: A Mac nobody has used Flight Deck on

    private func prepare() throws {
        let files = FileManager.default
        try? files.removeItem(at: Self.root)
        try files.createDirectory(at: Self.claudeHome, withIntermediateDirectories: true)
        // claude reads .claude/CLAUDE.md in every folder above the one it works in, so from ~/Products it
        // finds this Mac's own, which the person this test plays does not have.
        try Data(#"{"claudeMdExcludes": ["\#(Self.home.path)/.claude/**"]}"#.utf8)
            .write(to: Self.claudeHome.appendingPathComponent("settings.json"))
        let id = "F11D0000-0000-4000-8000-000000000002"
        let account = #"{"agent":"claude","displayName":"First run","home":"\#(Self.claudeHome.absoluteString)","id":"\#(id)"}"#
        let preferences = #"{"globalFlags":{"passthrough":[],"values":{}},"projectFlags":{},"#
            + #""shell":{"clearChildSessionMarker":true,"environment":{}},"#
            + #""storedAccountList":{"entries":[{"account":\#(account)}]},"storedAccounts":[\#(account)],"#
            + #""storedAgentAccountDefaults":{"accounts":{"claude":"\#(id)"}}}"#
        UserDefaults().removePersistentDomain(forName: Self.suite)
        let defaults = try XCTUnwrap(UserDefaults(suiteName: Self.suite))
        defaults.set(Data(preferences.utf8), forKey: "preferences.v1")
        XCTAssertTrue(defaults.synchronize())
    }

    private func launch() {
        app = XCUIApplication()
        app.launchArguments += [
            "-ApplePersistenceIgnoreState", "YES",
            "-FlightDeckStateDir", Self.root.appendingPathComponent("state").path,
            "-FlightDeckPreferencesSuite", Self.suite,
            "-FlightDeckOfferFirstRun", "YES",
        ]
        app.launch()
        app.activate()
        XCTAssertTrue(app.windows.firstMatch.waitForExistence(timeout: 15), "no window appeared")
    }

    /// What claude wrote and ran goes with the run's result, then everything this made is removed.
    /// `smoke-remote.sh` ends the tabs' daemons with their claude.
    private func finish() {
        let files = FileManager.default
        for folder in [Self.product.appendingPathComponent(".guide"), Self.claudeHome.appendingPathComponent("projects")] {
            for case let file as URL in files.enumerator(at: folder, includingPropertiesForKeys: nil) ?? .init() {
                guard !file.hasDirectoryPath, let data = try? Data(contentsOf: file) else { continue }
                attach(XCTAttachment(data: data, uniformTypeIdentifier: "public.plain-text"), "file " + file.lastPathComponent)
            }
        }
        app.terminate()
        guard madeProducts else { return }
        // The product's own server outlives the tab when claude detached it.
        for pid in processes(in: Self.products) { kill(pid, SIGTERM) }
        wait(1)
        try? files.removeItem(at: Self.products)
        try? files.removeItem(at: Self.root)
        UserDefaults().removePersistentDomain(forName: Self.suite)
        XCTAssertFalse(files.fileExists(atPath: Self.products.path), "~/Products was left behind")
    }

    private func processes(in folder: URL) -> [pid_t] {
        let lsof = Process(), output = Pipe()
        lsof.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        lsof.arguments = ["-a", "-u", String(getuid()), "-d", "cwd", "-Fpn"]
        lsof.standardOutput = output
        lsof.standardError = FileHandle.nullDevice
        guard (try? lsof.run()) != nil else { return [] }
        let text = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        var pid: pid_t = 0, found: [pid_t] = []
        for line in text.split(separator: "\n") {
            if line.hasPrefix("p") { pid = pid_t(line.dropFirst()) ?? 0 }
            if line.hasPrefix("n"), pid > 1, line.dropFirst() == folder.path || line.dropFirst().hasPrefix(folder.path + "/") { found.append(pid) }
        }
        return found
    }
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
