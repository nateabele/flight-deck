import AppKit
import XCTest
@testable import FlightDeck

/// What ⌘-click on a plan link does: the resolution table over a fake file system (nothing on
/// disk is touched, nothing is opened), then the editor itself — ⌘-click opens through the
/// opener seam, a plain click never does, ⌘-hover underlines and names the target.
final class PlanLinksTests: XCTestCase {
    private let project = "/Users/me/larkOS"
    private let home = NSHomeDirectory()

    /// The fake disk: files, one executable, directories.
    private func probe(_ path: String) -> PlanLinks.Entry? {
        switch path {
        case "/Users/me/larkOS/README.md", "/Users/me/larkOS/docs/x.md", "/Users/me/larkOS/src/a.ts",
             "/Users/me/larkOS/Sources/App.swift", "/abs/notes.txt", home + "/plans/p.md", "/Users/me/larkOS/scripts/deploy.sh",
             "/Users/me/larkOS/wipe.command", "/Users/me/larkOS/My File.md":
            return .file(executable: false)
        case "/Users/me/larkOS/bin/tool": return .file(executable: true)
        case "/Users/me/larkOS/docs", "/Applications/Evil.app": return .directory
        default: return nil
        }
    }

    private func resolve(_ raw: String, project: String? = "/Users/me/larkOS") -> PlanLinkTarget {
        PlanLinks.resolve(raw, projectPath: project, probe: probe)
    }

    private func file(_ path: String) -> PlanLinkTarget { .file(URL(fileURLWithPath: path)) }
    private func reveal(_ path: String) -> PlanLinkTarget { .reveal(URL(fileURLWithPath: path)) }

    func testWebSchemesOpenInTheBrowser() {
        XCTAssertEqual(resolve("https://example.com/a?b=1#c"), .web(URL(string: "https://example.com/a?b=1#c")!))
        XCTAssertEqual(resolve("http://x.y"), .web(URL(string: "http://x.y")!))
        XCTAssertEqual(resolve("mailto:ops@example.com"), .web(URL(string: "mailto:ops@example.com")!))
        XCTAssertEqual(resolve("<https://example.com>"), .web(URL(string: "https://example.com")!), "autolink brackets")
        XCTAssertEqual(resolve("https://example.com \"The title\""), .web(URL(string: "https://example.com")!), "a link title is not the target")
    }

    func testFilePathsResolve() {
        XCTAssertEqual(resolve("/abs/notes.txt"), edit("/abs/notes.txt"), "absolute")
        XCTAssertEqual(resolve("~/plans/p.md"), file(home + "/plans/p.md"), "~")
        XCTAssertEqual(resolve("file:///abs/notes.txt"), edit("/abs/notes.txt"), "file://")
        XCTAssertEqual(resolve("docs/x.md"), file("/Users/me/larkOS/docs/x.md"), "relative to the project")
        XCTAssertEqual(resolve("./src/a.ts"), edit("/Users/me/larkOS/src/a.ts"), "./relative")
        XCTAssertEqual(resolve("docs/../README.md"), file("/Users/me/larkOS/README.md"), "dot-dot standardized")
        XCTAssertEqual(resolve("My%20File.md"), file("/Users/me/larkOS/My File.md"), "percent-encoded")
    }

    func testLineAndAnchorSuffixesAreStripped() {
        XCTAssertEqual(resolve("Sources/App.swift:42"), edit("/Users/me/larkOS/Sources/App.swift"), ":line")
        XCTAssertEqual(resolve("Sources/App.swift:42:7"), edit("/Users/me/larkOS/Sources/App.swift"), ":line:col")
        XCTAssertEqual(resolve("Sources/App.swift#L42"), edit("/Users/me/larkOS/Sources/App.swift"), "#L")
        XCTAssertEqual(resolve("Sources/App.swift#L42-L50"), edit("/Users/me/larkOS/Sources/App.swift"), "#L range")
        XCTAssertEqual(resolve("docs/x.md#setup"), file("/Users/me/larkOS/docs/x.md"), "#fragment")
        XCTAssertEqual(resolve("/Users/me/larkOS/README.md:3"), file("/Users/me/larkOS/README.md"))
        XCTAssertEqual(resolve("file:///abs/notes.txt:9"), edit("/abs/notes.txt"))
        // `README.md:42` is a path and a line, never the scheme `readme.md`.
        XCTAssertNil(PlanLinks.scheme(of: "README.md:42"))
        XCTAssertNil(PlanLinks.scheme(of: "Makefile:12"))
        XCTAssertEqual(PlanLinks.scheme(of: "javascript:alert(1)"), "javascript")
    }

    private func edit(_ path: String) -> PlanLinkTarget { .edit(URL(fileURLWithPath: path)) }

    /// Source and scripts open in the default text EDITOR — their own handler may run them
    /// (Python Launcher for .py, Terminal for .command/.sh) — and are never just revealed: plan
    /// links mostly point at code, which is what the human wants to read.
    func testSourceAndScriptsOpenInTheEditor() {
        XCTAssertEqual(resolve("scripts/deploy.sh"), edit("/Users/me/larkOS/scripts/deploy.sh"), ".sh, not Terminal")
        XCTAssertEqual(resolve("wipe.command"), edit("/Users/me/larkOS/wipe.command"), ".command, not Terminal")
        XCTAssertEqual(resolve("src/a.ts"), edit("/Users/me/larkOS/src/a.ts"))
        XCTAssertEqual(resolve("Sources/App.swift:42"), edit("/Users/me/larkOS/Sources/App.swift"))
        for ext in ["py", "js", "ts", "sh", "command", "zsh", "rb", "swift", "go", "rs", "c", "json", "yaml", "toml"] {
            XCTAssertEqual(PlanLinks.kind(of: URL(fileURLWithPath: "/x/f." + ext), executable: false), .edit, ext)
        }
        XCTAssertEqual(PlanLinks.kind(of: URL(fileURLWithPath: "/x/run.sh"), executable: true), .edit, "an executable script is still text")
    }

    /// Finder is only for what can't be read as text and would run: bundles, non-text
    /// executables, installers, disk images, Terminal/Automator/AppleScript documents.
    func testDirectoriesAndRunnableBinariesAreRevealed() {
        XCTAssertEqual(resolve("docs"), reveal("/Users/me/larkOS/docs"), "a directory shows in Finder")
        XCTAssertEqual(resolve("docs/"), reveal("/Users/me/larkOS/docs"))
        XCTAssertEqual(resolve("bin/tool"), reveal("/Users/me/larkOS/bin/tool"), "an executable bit, no extension: a binary")
        XCTAssertEqual(resolve("/Applications/Evil.app"), reveal("/Applications/Evil.app"))
        for ext in ["app", "pkg", "mpkg", "dmg", "terminal", "workflow", "scpt"] {
            XCTAssertEqual(PlanLinks.kind(of: URL(fileURLWithPath: "/x/f." + ext), executable: false), .reveal, ext)
        }
        for ext in ["md", "pdf", "png", "html"] {
            XCTAssertEqual(PlanLinks.kind(of: URL(fileURLWithPath: "/x/f." + ext), executable: false), .open, ext)
        }
    }

    func testMissingAndUnsupported() {
        XCTAssertEqual(resolve("docs/gone.md"), .missing("/Users/me/larkOS/docs/gone.md"))
        XCTAssertEqual(resolve("docs/x.md", project: nil), .missing("docs/x.md"), "relative with no project to resolve against")
        XCTAssertEqual(resolve("javascript:alert(1)"), .unsupported)
        XCTAssertEqual(resolve("vscode://file/x"), .unsupported)
        XCTAssertEqual(resolve("#heading"), .unsupported, "an in-document anchor")
        XCTAssertEqual(resolve("  "), .unsupported)
    }

    func testOpenerDoesWhatTheTargetSays() {
        var opened: [URL] = [], revealed: [URL] = [], beeps = 0
        var edited: [URL] = []
        let opener = PlanLinkOpener(open: { opened.append($0) }, edit: { edited.append($0) }, reveal: { revealed.append($0) },
                                    beep: { beeps += 1 }, probe: { _ in nil })
        opener.perform(.web(URL(string: "https://x.y")!))
        opener.perform(file("/a.md"))
        opener.perform(edit("/s.py"))
        XCTAssertEqual(edited, [URL(fileURLWithPath: "/s.py")], "a script goes to the editor, never its own handler")
        opener.perform(reveal("/d"))
        opener.perform(.missing("/gone"))
        opener.perform(.unsupported)
        XCTAssertEqual(opened, [URL(string: "https://x.y")!, URL(fileURLWithPath: "/a.md")])
        XCTAssertEqual(revealed, [URL(fileURLWithPath: "/d")])
        XCTAssertEqual(beeps, 1, "missing beeps; unsupported does nothing at all")
    }

    func testDescribeForTheHoverTip() {
        XCTAssertEqual(PlanLinks.describe(.web(URL(string: "https://x.y/a")!)), "https://x.y/a")
        XCTAssertEqual(PlanLinks.describe(file(home + "/p.md")), "~/p.md")
        XCTAssertEqual(PlanLinks.describe(.missing("/gone.md")), "Not found: /gone.md")
        XCTAssertTrue(PlanLinks.describe(reveal("/d")).hasSuffix("shows in Finder"))
    }

    // MARK: - In the editor

    @MainActor
    private final class Recorder {
        var opened: [URL] = []
        var revealed: [URL] = []
        var beeps = 0
    }

    /// A styled plan in a real TextKit 2 view in a window, its opener recording instead of opening.
    @MainActor
    private func editor(_ text: String) -> (PlanTextView.Coordinator, PlanNSTextView, NSWindow, Recorder) {
        let view = PlanTextView(text: .constant(text), editable: true, onCommit: { _ in }, incoming: nil, onShowIncoming: {})
        let coordinator = view.makeCoordinator()
        let container = PlanEditorContainer(onShow: {})
        let window = NSWindow(contentRect: NSRect(x: -10_000, y: -10_000, width: 700, height: 400), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        container.frame = NSRect(x: 0, y: 0, width: 700, height: 400)
        window.contentView = container
        coordinator.textView = container.textView
        container.textView.delegate = coordinator
        container.textView.textStorage?.delegate = coordinator
        coordinator.load(text)
        container.layoutSubtreeIfNeeded()
        container.textView.displayIfNeeded()
        window.makeFirstResponder(container.textView)
        let recorder = Recorder()
        container.textView.projectPath = project
        container.textView.linkOpener = PlanLinkOpener(open: { recorder.opened.append($0) }, reveal: { recorder.revealed.append($0) },
                                                       beep: { recorder.beeps += 1 }, probe: probe)
        return (coordinator, container.textView, window, recorder)
    }

    /// The middle of `word`'s glyphs, in view coordinates — laid out as a display would, since
    /// a caret move restyles the blocks it leaves and enters.
    @MainActor
    private func point(of word: String, in view: PlanNSTextView) -> NSPoint {
        view.textLayoutManager?.textViewportLayoutController.layoutViewport()
        view.displayIfNeeded()
        let range = (view.string as NSString).range(of: word)
        let rect = view.segmentRects(range).first!
        return NSPoint(x: rect.midX, y: rect.midY)
    }

    @MainActor
    private func mouse(_ type: NSEvent.EventType, at point: NSPoint, in view: NSView, command: Bool, window: NSWindow,
                       age: TimeInterval = 0) -> NSEvent {
        NSEvent.mouseEvent(with: type, location: view.convert(point, to: nil), modifierFlags: command ? [.command] : [],
                           timestamp: ProcessInfo.processInfo.systemUptime - age, windowNumber: window.windowNumber, context: nil,
                           eventNumber: 0, clickCount: 1, pressure: 1)!
    }

    @MainActor
    /// `age` dates the click's events that many seconds back: a click AppKit dispatches late.
    private func click(_ view: PlanNSTextView, at point: NSPoint, command: Bool, window: NSWindow, age: TimeInterval = 0) {
        // AppKit's own click tracks the mouse until the up: queue it first, so the loop ends. A
        // ⌘-click on a link never reaches it, so its up is drained here.
        window.postEvent(mouse(.leftMouseUp, at: point, in: view, command: command, window: window, age: age), atStart: false)
        view.mouseDown(with: mouse(.leftMouseDown, at: point, in: view, command: command, window: window, age: age))
        while window.nextEvent(matching: .leftMouseUp, until: .distantPast, inMode: .default, dequeue: true) != nil {}
    }

    /// ⌘-click on a Markdown link opens its target — read from the parse, though `(docs/x.md)` is
    /// hidden off the caret block. A plain click on the same text places the caret and opens
    /// nothing: this is an editor.
    @MainActor
    func testCommandClickOpensAndAPlainClickPlacesTheCaret() {
        let text = "# Plan\n\nSee [the doc](docs/x.md) and https://example.com/a. Then [gone](nope.md).\n\nEnd."
        let (coordinator, view, window, recorder) = editor(text)
        defer { coordinator.timer?.invalidate(); window.close() }

        // Through AppKit's own click tracking (which a synthesized click can't fully drive —
        // where the caret lands is checked through `linkClicked` below).
        click(view, at: point(of: "the doc", in: view), command: false, window: window)
        XCTAssertEqual(recorder.opened, [], "a plain click never navigates")

        // AppKit's link click without ⌘ places the caret where the click was; with ⌘, or with no
        // mouse event at all (VoiceOver's press), it opens.
        let doc = (text as NSString).range(of: "the doc")
        let over = point(of: "the doc", in: view)
        view.linkClicked(at: doc.location + 2, event: mouse(.leftMouseUp, at: over, in: view, command: false, window: window))
        XCTAssertEqual(recorder.opened, [])
        // Where the click was (placing it reveals the block's syntax, so the glyphs then move).
        XCTAssertEqual(view.selectedRange().length, 0)
        XCTAssertTrue(NSLocationInRange(view.selectedRange().location, NSRange(location: doc.location, length: doc.length + 1)),
                      "\(view.selectedRange())")
        view.linkClicked(at: doc.location + 2, event: mouse(.leftMouseUp, at: over, in: view, command: true, window: window))
        XCTAssertEqual(recorder.opened.count, 1)
        recorder.opened = []

        // The plain click revealed the block's syntax; ⌘-click from elsewhere, off it.
        view.setSelectedRange(NSRange(location: (text as NSString).range(of: "End").location, length: 0))
        click(view, at: point(of: "the doc", in: view), command: true, window: window)
        XCTAssertEqual(recorder.opened, [URL(fileURLWithPath: "/Users/me/larkOS/docs/x.md")])

        click(view, at: point(of: "example.com", in: view), command: true, window: window)
        XCTAssertEqual(recorder.opened.last, URL(string: "https://example.com/a"), "bare URL, the trailing full stop left out")

        click(view, at: point(of: "gone", in: view), command: true, window: window)
        XCTAssertEqual(recorder.beeps, 1, "a missing file beeps")
        XCTAssertEqual(view.linkTip?.transient, true, "…and says so inline")
        XCTAssertEqual(view.linkTip?.label.stringValue, "Not found: /Users/me/larkOS/nope.md")
        XCTAssertEqual(recorder.opened.count, 2)

        // ⌘-click on plain prose is AppKit's (no link, nothing opened).
        click(view, at: point(of: "Then", in: view), command: true, window: window)
        XCTAssertEqual(recorder.opened.count, 2)
    }

    /// VoiceOver's press on the AXLink arrives as `clicked(onLink:at:)` with no mouse event:
    /// it opens. The `.link` attribute is what exposes the AXLink.
    @MainActor
    func testAccessibilityPressOpensTheLink() {
        let text = "Read [the doc](docs/x.md)."
        let (coordinator, view, window, recorder) = editor(text)
        defer { coordinator.timer?.invalidate(); window.close() }
        let at = (text as NSString).range(of: "the doc").location
        XCTAssertNotNil(view.textStorage?.attribute(.link, at: at, effectiveRange: nil), "an AXLink for VoiceOver")
        view.clicked(onLink: "docs/x.md", at: at + 1)
        XCTAssertEqual(recorder.opened, [URL(fileURLWithPath: "/Users/me/larkOS/docs/x.md")])
    }

    /// AppKit keeps `NSApp.currentEvent` as the last event the app took until it takes another,
    /// so a press that arrives with no event of its own (VoiceOver's) can find an old plain click
    /// there: one another window handled, or one this window handled seconds ago. Neither is this
    /// press, and it opens.
    @MainActor
    func testAnAccessibilityPressAfterAnOldPlainClickStillOpens() {
        let text = "Read [the doc](docs/x.md)."
        let (coordinator, view, window, recorder) = editor(text)
        defer { coordinator.timer?.invalidate(); window.close(); Self.take(Self.harmless()) }
        let at = (text as NSString).range(of: "the doc").location
        let target = URL(fileURLWithPath: "/Users/me/larkOS/docs/x.md")
        let now = ProcessInfo.processInfo.systemUptime

        Self.take(Self.plainUp(window: 0, at: now))
        XCTAssertEqual(NSApp.currentEvent?.type, .leftMouseUp, "AppKit keeps the event it last took")
        view.clicked(onLink: "docs/x.md", at: at + 1)
        XCTAssertEqual(recorder.opened, [target], "another window's click is not this press")

        recorder.opened = []
        Self.take(Self.plainUp(window: window.windowNumber, at: now - 5))
        view.clicked(onLink: "docs/x.md", at: at + 1)
        XCTAssertEqual(recorder.opened, [target], "this window's click from five seconds ago is not this press")

    }

    /// AppKit calls `clicked(onLink:at:)` from inside `-[NSTextView mouseDown:]` for a click, and
    /// from `-[NSAccessibilityElement accessibilityPerformPress]` (the text's AXLink) for VoiceOver.
    /// A plain click dispatched late — a busy main thread, a long layout — is still a click in an
    /// editor: the caret goes there and nothing opens, however old its events are.
    @MainActor
    func testALatePlainClickStillPlacesTheCaret() {
        let text = "Read [the doc](docs/x.md) now."
        let (coordinator, view, window, recorder) = editor(text)
        defer { coordinator.timer?.invalidate(); window.close(); Self.take(Self.harmless()) }
        let doc = (text as NSString).range(of: "the doc")
        click(view, at: point(of: "the doc", in: view), command: false, window: window, age: 5)
        XCTAssertEqual(recorder.opened, [], "a plain click never navigates")
        XCTAssertTrue(NSLocationInRange(view.selectedRange().location, NSRange(location: doc.location, length: doc.length + 1)),
                      "\(view.selectedRange())")
    }

    /// VoiceOver's press on the AXLink right after a plain click in the same window: the click's
    /// mouse-up is still `NSApp.currentEvent`, and is not this press's cause. It opens.
    @MainActor
    func testAnAccessibilityPressRightAfterAPlainClickOpens() throws {
        let text = "Read [the doc](docs/x.md) now."
        let (coordinator, view, window, recorder) = editor(text)
        defer { coordinator.timer?.invalidate(); window.close(); Self.take(Self.harmless()) }
        click(view, at: point(of: "the doc", in: view), command: false, window: window)
        XCTAssertEqual(recorder.opened, [])
        XCTAssertEqual(NSApp.currentEvent?.type, .leftMouseUp, "the click's up is still the current event")
        let link = try XCTUnwrap(((view.accessibilityAttributeValue(.children) as? [Any]) ?? [])
            .compactMap { $0 as? NSAccessibilityElement }.first { $0.accessibilityRole() == .link }, "the AXLink")
        _ = link.accessibilityPerformPress()
        XCTAssertEqual(recorder.opened, [URL(fileURLWithPath: "/Users/me/larkOS/docs/x.md")])
    }

    @MainActor
    private static func plainUp(window: Int, at timestamp: TimeInterval) -> NSEvent {
        NSEvent.mouseEvent(with: .leftMouseUp, location: .zero, modifierFlags: [], timestamp: timestamp, windowNumber: window,
                           context: nil, eventNumber: 0, clickCount: 1, pressure: 0)!
    }

    @MainActor
    private static func harmless() -> NSEvent {
        NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [], timestamp: ProcessInfo.processInfo.systemUptime,
                           windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0)!
    }

    /// Posts `event` and takes it from the queue, as the run loop would: it is then `NSApp.currentEvent`.
    @MainActor
    private static func take(_ event: NSEvent) {
        NSApp.postEvent(event, atStart: false)
        _ = NSApp.nextEvent(matching: NSEvent.EventTypeMask(type: event.type), until: Date(timeIntervalSinceNow: 1),
                            inMode: .default, dequeue: true)
    }

    /// ⌘ over a link underlines it and shows where it goes; releasing ⌘ (or leaving the link)
    /// takes both away. The underline is drawn over the text: the stored plan never changes.
    @MainActor
    func testCommandHoverUnderlinesAndNamesTheTarget() {
        let text = "Read [the doc](docs/x.md) now."
        let (coordinator, view, window, _) = editor(text)
        defer { coordinator.timer?.invalidate(); window.close() }
        let over = point(of: "the doc", in: view)
        let doc = (text as NSString).range(of: "the doc")

        view.updateLinkHover(at: over, command: false)
        XCTAssertNil(view.hoveredLink, "no ⌘, no hover")
        view.updateLinkHover(at: over, command: true)
        XCTAssertEqual(view.hoveredLink, doc)
        XCTAssertEqual(view.linkTip?.label.stringValue, "/Users/me/larkOS/docs/x.md")
        XCTAssertEqual(view.linkTip?.transient, false)
        XCTAssertEqual(view.linkUnderlines.count, 1, "underlined")
        XCTAssertEqual(view.linkUnderlines.first?.frame.minX ?? 0, view.segmentRects(doc)[0].minX, accuracy: 0.5)
        XCTAssertNil(view.textStorage?.attribute(.underlineStyle, at: doc.location + 1, effectiveRange: nil), "not in the storage")

        view.updateLinkHover(at: point(of: "now", in: view), command: true)
        XCTAssertNil(view.hoveredLink, "off the link")
        XCTAssertNil(view.linkTip)
        XCTAssertEqual(view.linkUnderlines.count, 0)

        view.updateLinkHover(at: over, command: true)
        view.updateLinkHover(at: over, command: false)
        XCTAssertNil(view.hoveredLink, "⌘ released")
        XCTAssertEqual(view.linkUnderlines.count, 0)
        XCTAssertEqual(view.string, text)
    }
}
