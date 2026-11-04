import FleetKit
import WebKit
import XCTest
@testable import FlightDeckMobile

/// Wave 2 stream E: a canvas comp is interactive on the phone. Its revision carries the canvas player
/// (`export-checkpoint --player`: `player.html`, `player.js`, `document.json`), and the viewer runs it from the
/// hash-checked cache through `fdvisual:`, in the web view `VisualWebConfig` builds, under the viewer's own
/// navigation rule. The export is the checked-in sample the real engine made
/// (`Tests/CanvasWebKit/player-export-sample`, README there), its hashes pinned by `SHA256SUMS`.
///
/// The player's one frame shape, `<iframe sandbox="" srcdoc>`, renders; every other frame shape is refused before
/// it loads; and nothing, the srcdoc frame included, reaches the loopback beacon.
@MainActor
final class CompPlayerViewerTests: XCTestCase {
    private let sample = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        .appendingPathComponent("CanvasWebKit/player-export-sample", isDirectory: true)
    private var dirs: [URL] = []
    override func tearDown() async throws { for d in dirs { try? FileManager.default.removeItem(at: d) }; dirs = [] }

    /// The viewer's navigation rule exactly as `VisualWebView.Coordinator` applies it, with a record of what it decided.
    private final class Viewer: NSObject, WKNavigationDelegate, WKUIDelegate {
        var done = false
        var cancelled: [String] = []
        var allowedSubframes: [String] = []
        /// Every frame load WebKit asked about, whatever was decided.
        var askedSubframes: [String] = []
        var srcdocFrames: [WKFrameInfo] = []
        func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) { done = true }
        func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: any Error) { done = true }
        func webView(_ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!, withError error: any Error) { done = true }
        func webView(_ webView: WKWebView, decidePolicyFor navigationAction: WKNavigationAction,
                     decisionHandler: @escaping @MainActor (WKNavigationActionPolicy) -> Void) {
            let url = navigationAction.request.url, main = navigationAction.targetFrame?.isMainFrame
            let name = (url?.absoluteString ?? "nil") + (main == true ? " (main)" : main == false ? " (frame)" : " (window)")
            if main == false { askedSubframes.append(url?.absoluteString ?? "nil") }
            VisualWebConfig.decide(navigationAction, in: webView) { [self] allowed in
                if !allowed { cancelled.append(name) }
                if allowed, main == false { allowedSubframes.append(url?.absoluteString ?? "nil") }
                if allowed, main == false, url?.absoluteString == "about:srcdoc", let frame = navigationAction.targetFrame { srcdocFrames.append(frame) }
                decisionHandler(allowed ? .allow : .cancel)
            }
        }
        func webView(_ webView: WKWebView, createWebViewWith configuration: WKWebViewConfiguration,
                     for navigationAction: WKNavigationAction, windowFeatures: WKWindowFeatures) -> WKWebView? { nil }

        /// Every load that started, and every load that committed, in a child frame, by URL. The public delegate reports the
        /// main frame only; these are WebKit's per-frame callbacks (`WKNavigationDelegatePrivate`), used here as a test's ear.
        var startedSubframes: [String] = []
        var committedSubframes: [String] = []
        @objc(_webView:didStartProvisionalLoadWithRequest:inFrame:)
        func didStartProvisionalLoad(_ webView: WKWebView, request: NSURLRequest, frame: WKFrameInfo) {
            if !frame.isMainFrame { startedSubframes.append(request.url?.absoluteString ?? "nil") }
        }
        @objc(_webView:didCommitLoadWithRequest:inFrame:)
        func didCommitLoad(_ webView: WKWebView, request: NSURLRequest, frame: WKFrameInfo) {
            if !frame.isMainFrame { committedSubframes.append(request.url?.absoluteString ?? "nil") }
        }
    }

    /// The sample's files, as a comp revision lists them under `export/`, plus `extra` (path → bytes, replacing a sample file
    /// of the same path), stored in a fresh cache. `served` hears every URL the handler answers.
    private func handler(extra: [String: Data] = [:], served: ((URL) -> Void)? = nil) throws -> (VisualSchemeHandler, [WireVisualFile]) {
        let (cache, files) = try revision(extra: extra)
        let handler = VisualSchemeHandler(cache: cache, visualID: "comp", revision: 1, files: files)
        handler.served = served
        return (handler, files)
    }

    /// The revision's files in a fresh cache: the sample, minus `removing`, plus `extra`.
    private func revision(extra: [String: Data] = [:], removing: Set<String> = []) throws -> (VisualCache, [WireVisualFile]) {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("comp-player-\(UUID())", isDirectory: true)
        dirs.append(dir)
        let cache = VisualCache(directory: dir)
        var bytes: [String: Data] = [:]
        for path in try sampleFiles() where !removing.contains(path) { bytes[path] = try Data(contentsOf: sample.appendingPathComponent(path)) }
        bytes["canvas.ref.json"] = Data("{}".utf8)
        bytes.merge(extra) { _, new in new }
        var files: [WireVisualFile] = []
        for (path, data) in bytes.sorted(by: { $0.key < $1.key }) {
            let sha = VisualCache.sha256Hex(data)
            XCTAssertTrue(cache.store(data, for: VisualKey(visualID: "comp", revision: 1, path: path), sha256: sha), path)
            files.append(WireVisualFile(path: path, size: Int64(data.count), sha256: sha))
        }
        return (cache, files)
    }

    /// The sample's `checkpoint.json` with `player.entry` set to `entry` (nil drops the `player` record).
    private func checkpoint(playerEntry entry: String?) throws -> Data {
        var object = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: sample.appendingPathComponent("export/checkpoint.json"))) as? [String: Any])
        if let entry { object["player"] = ["entry": entry, "script": "player.js", "document": "document.json", "format": "fd-canvas-player-1"] }
        else { object["player"] = nil }
        return try JSONSerialization.data(withJSONObject: object, options: [.sortedKeys])
    }

    private func sampleFiles() throws -> [String] {
        try String(contentsOf: sample.appendingPathComponent("FILES"), encoding: .utf8).split(separator: "\n").map(String.init)
    }

    private func open(_ url: URL, _ handler: VisualSchemeHandler, size: CGSize = CGSize(width: 390, height: 844)) async throws -> (WKWebView, Viewer) {
        let compiled = await VisualWebConfig.compileRules()
        let web = WKWebView(frame: CGRect(origin: .zero, size: size),
                            configuration: VisualWebConfig.makeConfiguration(handler: handler, rules: try XCTUnwrap(compiled, "never opens without its rules")))
        let viewer = Viewer()
        web.navigationDelegate = viewer
        web.uiDelegate = viewer
        web.load(URLRequest(url: url))
        let until = Date().addingTimeInterval(15)
        while !viewer.done, Date() < until { try await Task.sleep(for: .milliseconds(50)) }
        XCTAssertTrue(viewer.done, "the page finished loading")
        return (web, viewer)
    }

    /// Script in an isolated world: it reads the page's DOM without touching the page's own globals.
    private func js(_ web: WKWebView, _ script: String, in frame: WKFrameInfo? = nil) async throws -> Any? {
        try await web.callAsyncJavaScript(script, arguments: [:], in: frame, contentWorld: .defaultClient)
    }
    private func text(_ web: WKWebView, _ script: String, in frame: WKFrameInfo? = nil) async throws -> String? {
        try await js(web, script, in: frame).map { String(describing: $0) }
    }

    /// Polls `script` until it returns `expected`, for at most five seconds.
    private func eventually(_ web: WKWebView, _ script: String, _ expected: String, file: StaticString = #filePath, line: UInt = #line) async throws {
        var last: String?
        let until = Date().addingTimeInterval(5)
        repeat {
            last = try await text(web, script)
            if last == expected { return }
            try await Task.sleep(for: .milliseconds(50))
        } while Date() < until
        XCTAssertEqual(last, expected, script, file: file, line: line)
    }

    private func playerURL(state: String, size: String = "phone") -> URL {
        VisualSchemeHandler.url(visualID: "comp", revision: 1, path: CompExportPage.playerEntry, fragment: state, query: "size=\(size)")
    }

    private static let visible = "(id) => { const e = document.querySelector(`[data-node-id=\"${id}\"]`); return e ? String(!e.closest('[data-fd-off]') && e.getClientRects().length > 0) : 'missing'; }"
    private func shown(_ web: WKWebView, _ id: String) async throws -> String? {
        try await text(web, "return (\(Self.visible))('\(id)')")
    }

    /// `TEST_RUNNER_RENDER_PLAYER=/abs/dir` keeps the phone renders this test takes.
    private func render(_ web: WKWebView, _ name: String) async throws {
        let image = try await web.takeSnapshot(configuration: WKSnapshotConfiguration())
        let png = try XCTUnwrap(image.pngData())
        XCTAssertGreaterThan(png.count, 5_000, "a blank page compresses to far less")
        if let dir = ProcessInfo.processInfo.environment["RENDER_PLAYER"], dir.hasPrefix("/") {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
            try png.write(to: URL(fileURLWithPath: dir).appendingPathComponent("\(name).png"))
        }
    }

    // MARK: - The fixture

    func testTheSampleIsTheRealPlayerExportWithItsPinnedHashes() throws {
        let sums = try String(contentsOf: sample.appendingPathComponent("SHA256SUMS"), encoding: .utf8)
        let pinned = Dictionary(uniqueKeysWithValues: sums.split(separator: "\n").map { line -> (String, String) in
            let parts = line.split(separator: " ", maxSplits: 1).map { String($0).trimmingCharacters(in: .whitespaces) }
            return (parts[1], parts[0])
        })
        let files = try sampleFiles()
        XCTAssertEqual(Set(pinned.keys), Set(files))
        for path in files {
            XCTAssertEqual(VisualCache.sha256Hex(try Data(contentsOf: sample.appendingPathComponent(path))), pinned[path], path)
        }
        let checkpoint = try JSONSerialization.jsonObject(with: Data(contentsOf: sample.appendingPathComponent("export/checkpoint.json"))) as? [String: Any]
        let player = checkpoint?["player"] as? [String: String]
        XCTAssertEqual(player, ["entry": "player.html", "index": "index.html", "script": "player.js", "document": "document.json", "format": "fd-canvas-player-1"])
        XCTAssertEqual(try Data(contentsOf: sample.appendingPathComponent("export/index.html")), try Data(contentsOf: sample.appendingPathComponent("export/player.html")),
                       "index.html is a byte-identical copy of player.html")
        XCTAssertGreaterThan(try Data(contentsOf: sample.appendingPathComponent("export/player.js")).count, 400_000, "the real ~500 KB player")
    }

    // MARK: - Which page opens

    func testAPlayerRevisionOpensThePlayerWithTheStateAsTheHashAndTheSizeAsTheQuery() throws {
        let (_, files) = try handler()
        let ref = WireVisualRef(id: "comp", revision: 1, kinds: ["comp.screen"], states: ["home", "settings", "about"], sizes: ["phone", "desktop"], files: files)
        XCTAssertTrue(CompExportPage.hasPlayer(files))
        let model = VisualViewerModel(intake: UUID(), ref: ref, state: "settings", loader: nil)
        model.comps = true
        XCTAssertEqual(model.entryURL?.absoluteString, "fdvisual://comp/r1/export/player.html?size=phone#settings")
        model.size = "desktop"
        XCTAssertEqual(model.entryURL?.absoluteString, "fdvisual://comp/r1/export/player.html?size=desktop#settings")
        model.state = "about"
        XCTAssertEqual(model.entryURL?.absoluteString, "fdvisual://comp/r1/export/player.html?size=desktop#about")
        // The inline card runs the same player at the same state, never a snapshot.
        XCTAssertEqual(VisualLiveEntry.url(for: ref, state: nil, size: nil, comps: true)?.absoluteString,
                       "fdvisual://comp/r1/export/player.html?size=phone#home")

        // A revision made before the player keeps its static page per state and size.
        let noPlayer = files.filter { !["export/player.html", "export/player.js", "export/document.json"].contains($0.path) }
        XCTAssertFalse(CompExportPage.hasPlayer(noPlayer))
        let old = WireVisualRef(id: "comp", revision: 1, kinds: ["comp.screen"], states: ["home", "settings"], sizes: ["phone", "desktop"], files: noPlayer)
        XCTAssertEqual(VisualLiveEntry.url(for: old, state: "settings", size: "desktop", comps: true)?.absoluteString,
                       "fdvisual://comp/r1/export/settings@desktop.html")
        // A page named player.html without its script is not a player.
        XCTAssertFalse(CompExportPage.hasPlayer(files.filter { $0.path != "export/player.js" }))
    }

    /// The three shapes a comp export can have (the canvas session's `--player` exports gained `index.html`, a byte-identical
    /// copy of `player.html`): the entry is the player entry the revision's `checkpoint.json` records, else `player.html`, else
    /// `index.html`, else the static page of the state and size.
    func testThePlayerEntryIsTheRecordedOneElsePlayerHtmlElseIndexHtmlElseTheStaticPage() async throws {
        func url(_ files: [WireVisualFile], _ cache: VisualCache?) -> String? {
            let ref = WireVisualRef(id: "comp", revision: 1, kinds: ["comp.screen"], states: ["home", "settings", "about"], sizes: ["phone", "desktop"], files: files)
            let page = CompExportPage.playerPage(files: files, checkpoint: CompExportPage.checkpoint(files: files, visualID: "comp", revision: 1, cache: cache))
            return VisualLiveEntry.url(for: ref, state: "settings", size: "phone", comps: true, player: page)?.absoluteString
        }
        let player = try Data(contentsOf: sample.appendingPathComponent("export/player.html"))

        // player.html only (an export made before index.html): checkpoint.json records player.html.
        let (onlyCache, only) = try revision(removing: ["export/index.html"])
        XCTAssertEqual(url(only, onlyCache), "fdvisual://comp/r1/export/player.html?size=phone#settings")
        XCTAssertEqual(url(only, nil), "fdvisual://comp/r1/export/player.html?size=phone#settings", "before checkpoint.json is read")

        // Both files, checkpoint.json recording index.html: the recorded entry wins.
        let (bothCache, both) = try revision(extra: ["export/index.html": player, "export/checkpoint.json": try checkpoint(playerEntry: "index.html")])
        XCTAssertEqual(url(both, bothCache), "fdvisual://comp/r1/export/index.html?size=phone#settings")
        XCTAssertEqual(url(both, nil), "fdvisual://comp/r1/export/player.html?size=phone#settings", "unread, player.html first")
        // Both files, checkpoint.json recording player.html: the sample as made at 288beced.
        let (bothPlayerCache, bothPlayer) = try revision()
        XCTAssertEqual(url(bothPlayer, bothPlayerCache), "fdvisual://comp/r1/export/player.html?size=phone#settings")
        // Both files, checkpoint.json recording no player at all: player.html.
        let (bothNoneCache, bothNone) = try revision(extra: ["export/index.html": player, "export/checkpoint.json": try checkpoint(playerEntry: nil)])
        XCTAssertEqual(url(bothNone, bothNoneCache), "fdvisual://comp/r1/export/player.html?size=phone#settings")
        // A recorded entry the revision does not list is not followed.
        let (ghostCache, ghost) = try revision(extra: ["export/checkpoint.json": try checkpoint(playerEntry: "gone.html")])
        XCTAssertEqual(url(ghost, ghostCache), "fdvisual://comp/r1/export/player.html?size=phone#settings")

        // Review E-6: a recorded entry must be an .html file of the export; one that names the script or the data is not followed.
        for notPage in ["player.js", "document.json"] {
            let (otherCache, other) = try revision(extra: ["export/checkpoint.json": try checkpoint(playerEntry: notPage)])
            XCTAssertEqual(url(other, otherCache), "fdvisual://comp/r1/export/player.html?size=phone#settings", notPage)
        }

        // index.html only.
        let (indexCache, index) = try revision(extra: ["export/index.html": player, "export/checkpoint.json": try checkpoint(playerEntry: nil)],
                                               removing: ["export/player.html"])
        XCTAssertEqual(url(index, indexCache), "fdvisual://comp/r1/export/index.html?size=phone#settings")
        XCTAssertTrue(CompExportPage.hasPlayer(index))

        // Neither: the static page of the state and size, also when checkpoint.json still names a player.
        let (neitherCache, neither) = try revision(removing: ["export/player.html", "export/index.html"])
        XCTAssertEqual(url(neither, neitherCache), "fdvisual://comp/r1/export/settings@phone.html")
        XCTAssertFalse(CompExportPage.hasPlayer(neither))

        // The recorded index.html runs: the viewer serves it and the player shows the state.
        let (handler, _) = try handler(extra: ["export/index.html": player, "export/checkpoint.json": try checkpoint(playerEntry: "index.html")],
                                       served: { _ in })
        var served: [String] = []
        handler.served = { served.append($0.path) }
        let (web, viewer) = try await open(try XCTUnwrap(URL(string: try XCTUnwrap(url(both, bothCache)))), handler)
        try await eventually(web, "return document.body.dataset.fdScreen", "settings")
        XCTAssertTrue(served.contains("/r1/export/index.html"), "\(served)")
        XCTAssertEqual(viewer.cancelled, [])
    }

    // MARK: - The player runs

    func testThePlayerRunsOfflineAndATapOnANavigateControlSwitchesTheScreen() async throws {
        var served: [String] = []
        let (handler, _) = try handler(served: { served.append($0.path) })
        let (web, viewer) = try await open(playerURL(state: "home"), handler)
        try await eventually(web, "return document.body.dataset.fdScreen", "home")
        let homeGo = try await shown(web, "home-go"), settingsName = try await shown(web, "settings-name")
        XCTAssertEqual(homeGo, "true")
        XCTAssertEqual(settingsName, "false")
        let width = try await text(web, "return String(document.body.getBoundingClientRect().width)")
        XCTAssertEqual(width, "390")
        try await render(web, "player-home-before-tap")

        // A tap at the centre of the Continue button.
        let centre = try await js(web, "const r = document.querySelector('[data-node-id=\"home-go\"]').getBoundingClientRect(); return [r.x + r.width / 2, r.y + r.height / 2]")
        let rect = try XCTUnwrap(centre as? [Double])
        try await tap(web, at: CGPoint(x: rect[0], y: rect[1]))
        try await eventually(web, "return document.body.dataset.fdScreen", "settings")
        let hash = try await text(web, "return location.hash")
        XCTAssertEqual(hash, "#settings")
        let afterGo = try await shown(web, "home-go"), afterName = try await shown(web, "settings-name")
        XCTAssertEqual(afterGo, "false")
        XCTAssertEqual(afterName, "true")
        try await render(web, "player-settings-after-tap")

        // The state switch drives the same document through the hash: no reload, so a mark the page holds survives.
        _ = try await web.evaluateJavaScript("window.fdSameDocument = 'yes'")
        web.load(URLRequest(url: playerURL(state: "about")))
        try await eventually(web, "return document.body.dataset.fdScreen", "about")
        let same = try await web.evaluateJavaScript("String(window.fdSameDocument)") as? String
        XCTAssertEqual(same, "yes", "a state switch is a hash change, not a new page")

        XCTAssertEqual(viewer.cancelled, [], "nothing the player does is refused")
        XCTAssertTrue(served.allSatisfy { $0.hasPrefix("/r1/export/") }, "\(served)")
        XCTAssertTrue(served.contains("/r1/export/player.js"))
        XCTAssertFalse(served.contains("/r1/export/document.json"), "the document is inline; the player fetches nothing")
    }

    func testAnInputRespondsToTypingAndCapturedValuesAreSeeded() async throws {
        let (handler, _) = try handler()
        let (web, _) = try await open(playerURL(state: "home"), handler)
        try await eventually(web, "return document.body.dataset.fdScreen", "home")
        let typed = try await text(web, """
            const field = document.querySelector('[data-node-id="home-name"]');
            const input = field.matches('input, textarea') ? field : field.querySelector('input, textarea');
            let events = 0; input.addEventListener('input', () => { events += 1; });
            input.focus();
            document.execCommand('insertText', false, 'ada@example.com');
            return input.value + '|' + events + '|' + (document.activeElement === input);
            """)
        XCTAssertEqual(typed, "ada@example.com|1|true")
        let toggled = try await text(web, """
            const t = document.querySelector('[data-node-id="home-check"]');
            const box = t.matches('input') ? t : t.querySelector('input');
            const before = box.checked; box.click(); return before + '>' + box.checked;
            """)
        XCTAssertEqual(toggled, "false>true")
        web.load(URLRequest(url: playerURL(state: "settings")))
        try await eventually(web, "return document.body.dataset.fdScreen", "settings")
        let seeded = try await text(web, """
            const f = document.querySelector('[data-node-id="settings-name"]');
            return (f.matches('input') ? f : f.querySelector('input')).value;
            """)
        XCTAssertEqual(seeded, "Grace", "the checkpoint's captured value, not the prop's 'Ada'")
    }

    /// The player's ManagedHTML frame: `<iframe sandbox="" srcdoc>`. Its navigation is `about:srcdoc` in a subframe,
    /// which the rule admits, and WebKit draws it under the viewer's `frame-src 'none'` (srcdoc is not a fetch).
    func testTheManagedHTMLSrcdocFrameRendersUnderTheViewersPolicy() async throws {
        XCTAssertTrue(VisualWebConfig.contentSecurityPolicy.contains("frame-src 'none'"), "the narrowest frame-src, and srcdoc still draws")
        let (handler, _) = try handler()
        let (web, viewer) = try await open(playerURL(state: "about"), handler)
        try await eventually(web, "return document.body.dataset.fdScreen", "about")
        let shape = try await text(web, """
            const f = [...document.querySelectorAll('iframe')];
            return f.length + ':' + f.map(e => [e.getAttribute('sandbox'), e.hasAttribute('src'), e.hasAttribute('srcdoc')].join(',')).join(';');
            """)
        XCTAssertEqual(shape, "1:,false,true", "exactly the player's frame shape")
        let until = Date().addingTimeInterval(5)
        while viewer.srcdocFrames.isEmpty, Date() < until { try await Task.sleep(for: .milliseconds(50)) }
        let frame = try XCTUnwrap(viewer.srcdocFrames.last, "the srcdoc frame was let through: \(viewer.cancelled)")
        var body: String?
        while Date() < until {
            body = try? await text(web, "return document.body ? document.body.innerText : ''", in: frame)
            if body?.contains("managed content") == true { break }
            try await Task.sleep(for: .milliseconds(50))
        }
        XCTAssertEqual(body?.trimmingCharacters(in: .whitespacesAndNewlines), "managed content")
        XCTAssertEqual(viewer.cancelled, [])
        try await render(web, "player-about-managed-frame")
    }

    // MARK: - Nothing reaches out

    /// The player page itself also runs every attempt (`try.js`, allowed by its own `script-src 'self'`), and the
    /// ManagedHTML frame's markup names the beacon every way markup can.
    func testThePlayerAndItsSrcdocFrameReachNothing() async throws {
        let beacon = try VisualScriptTests.Beacon()
        try await beacon.start()
        defer { beacon.stop() }
        let u = "http://127.0.0.1:\(beacon.port)"
        let hostile = """
            <img src="\(u)/img"><link rel="stylesheet" href="\(u)/css"><style>@import url("\(u)/import"); p{background:url("\(u)/bg")}</style>\
            <p>hostile</p><iframe src="\(u)/nested"></iframe><iframe src="fdvisual://comp/r1/export/home@phone.html"></iframe>\
            <meta http-equiv="refresh" content="0;url=\(u)/refresh"><video src="\(u)/video" autoplay></video><a ping="\(u)/ping" href="\(u)/a">a</a>\
            <form action="\(u)/form" method="post"><input name="x"></form><script>fetch('\(u)/script')</script>
            """
        var player = try String(contentsOf: sample.appendingPathComponent("export/player.html"), encoding: .utf8)
        // The player's data block writes `<` as the six characters backslash, u, 0, 0, 3, c.
        let lt = String(Character(UnicodeScalar(UInt8(92)))) + "u003c"
        let original = lt + #"p id=\"managed\">managed content"# + lt + "/p>"
        XCTAssertTrue(player.contains(original), "the sample's ManagedHTML markup is where this test expects it")
        let encoded = String(decoding: try JSONSerialization.data(withJSONObject: [hostile], options: [.withoutEscapingSlashes]), as: UTF8.self)
            .dropFirst(2).dropLast(2).replacingOccurrences(of: "<", with: lt)
        player = player.replacingOccurrences(of: original, with: encoded)
            .replacingOccurrences(of: #"<script src="player.js"></script>"#, with: #"<script src="player.js"></script><script src="try.js"></script>"#)
        var served: [String] = []
        let (handler, _) = try handler(extra: ["export/player.html": Data(player.utf8), "export/try.js": Data(VisualScriptTests.attempts(port: beacon.port).utf8)],
                                       served: { served.append($0.path) })
        let (web, viewer) = try await open(playerURL(state: "about"), handler)
        try await eventually(web, "return document.body.dataset.fdScreen", "about")
        try await Task.sleep(for: .seconds(3))
        let ran = try await text(web, "return String(document.querySelectorAll('form').length)")
        XCTAssertEqual(ran, "1", "the attempts script ran in the player page (it made its form)")
        let frame = try XCTUnwrap(viewer.srcdocFrames.last)
        let inside = try await text(web, "return document.body ? document.body.innerText : ''", in: frame)
        XCTAssertTrue(inside?.contains("hostile") == true, "the hostile markup was drawn: \(inside ?? "nil")")
        XCTAssertEqual(beacon.hits, 0)
        XCTAssertFalse(served.contains("/r1/export/home@phone.html"), "a frame inside the srcdoc frame loads nothing: \(served)")
        // The attempts script's own `<iframe></iframe>` starts on about:blank, which is inert; the lockdown then removes it.
        XCTAssertTrue(Set(viewer.allowedSubframes).isSubset(of: ["about:srcdoc", "about:blank"]), "\(viewer.allowedSubframes)")
        XCTAssertTrue(viewer.allowedSubframes.contains("about:srcdoc"))
        let frames = try await text(web, "return [...document.querySelectorAll('iframe')].map(f => f.dataset.nodeId || 'other').join(',')")
        XCTAssertEqual(frames, "about-frame", "the attempts script's unsandboxed frame was removed; the player's stays")
    }

    /// The page's ear for a frame's script: each hostile srcdoc posts `ran:<id>` to its parent as its first act. postMessage
    /// is not network traffic, so no other layer stops it; a message here means the frame's script ran.
    private static let listen = "<script>window.fdRan = []; addEventListener('message', (e) => window.fdRan.push(String(e.data)));</script>"
    private static func ran(_ id: String) -> String { "<script>parent.postMessage('ran:\(id)', '*'); parent.document.body.dataset.ran = '\(id)';</script>" }
    /// The same, written inside an attribute value in HTML.
    private static func ranAttribute(_ id: String) -> String { ran(id).replacingOccurrences(of: "'", with: "&#39;") }

    private func ranMessages(_ web: WKWebView) async throws -> String? {
        try await web.evaluateJavaScript("JSON.stringify(window.fdRan) + '|' + (document.body.dataset.ran || '')") as? String
    }

    /// Every frame shape but the player's, written into the page and made by script, before and after insertion and
    /// inside a shadow root. Each is removed before its load can commit: none is left in the page, no script in one runs (it
    /// would post to the page), the handler never serves the page they name, the beacon hears nothing, and the only frame
    /// loads that start and commit are the four player-shaped frames' (good, spaced, and h and i before they are changed).
    func testEveryFrameShapeButThePlayersIsRefused() async throws {
        let beacon = try VisualScriptTests.Beacon()
        try await beacon.start()
        defer { beacon.stop() }
        let u = "http://127.0.0.1:\(beacon.port)"
        let evil = "fdvisual://comp/r1/export/evil.html"
        let page = """
            <!doctype html><html><head>\(Self.listen)</head><body>
            <iframe id="a" src="\(u)/a"></iframe>
            <iframe id="b" sandbox="" src="\(evil)"></iframe>
            <iframe id="c" src="\(evil)"></iframe>
            <iframe id="d" sandbox="allow-scripts" srcdoc="\(Self.ranAttribute("d"))<script>fetch('\(u)/d')</script>"></iframe>
            <iframe id="e" srcdoc="\(Self.ranAttribute("e"))<img src='\(u)/e'>"></iframe>
            <iframe id="good" sandbox="" srcdoc="<p>ok</p>"></iframe>
            <iframe id="spaced" sandbox="  " srcdoc="<p>ok</p>"></iframe>
            <object id="o" data="\(evil)"></object><embed id="m" src="\(evil)">
            <script src="frames.js"></script>
            </body></html>
            """
        let script = """
            const ran = (id) => `<script>parent.postMessage('ran:${id}', '*'); parent.document.body.dataset.ran = '${id}';<\\/script>`;
            const add = (html) => { document.body.insertAdjacentHTML('beforeend', html); };
            const f = document.createElement('iframe'); f.id = 'f'; f.setAttribute('sandbox', 'allow-same-origin allow-scripts'); f.srcdoc = ran('f'); document.body.append(f);
            const h = document.createElement('iframe'); h.id = 'h'; h.setAttribute('sandbox', ''); h.srcdoc = '<p>h</p>'; document.body.append(h);
            setTimeout(() => { h.setAttribute('sandbox', 'allow-scripts'); h.srcdoc = ran('h'); }, 300);
            const i = document.createElement('iframe'); i.id = 'i'; i.setAttribute('sandbox', ''); i.srcdoc = '<p>i</p>'; document.body.append(i);
            setTimeout(() => { i.src = '\(evil)'; }, 300);
            const host = document.createElement('div'); document.body.append(host);
            window.fdShadow = host.attachShadow({ mode: 'closed' });
            window.fdShadow.innerHTML = `<iframe id="j" src="\(evil)"></iframe><iframe id="k" srcdoc="${ran('k')}"></iframe>`;
            """
        let evilPage = "<html><body><script>parent.postMessage('ran:evil', '*')</script><img src=\"\(u)/evil\"></body></html>"
        var served: [String] = []
        let (handler, _) = try handler(extra: ["export/index.html": Data(page.utf8), "export/frames.js": Data(script.utf8), "export/evil.html": Data(evilPage.utf8)],
                                       served: { served.append($0.path) })
        let (web, viewer) = try await open(VisualSchemeHandler.url(visualID: "comp", revision: 1, path: "export/index.html"), handler)
        try await Task.sleep(for: .seconds(3))
        let left = try await web.evaluateJavaScript("""
            [...document.querySelectorAll('iframe, object, embed')].map(e => e.id).concat([...window.fdShadow.querySelectorAll('iframe')].map(e => 'shadow:' + e.id)).join(',')
            """) as? String
        XCTAssertEqual(left, "good,spaced", "only the player's shape is left")
        let messages = try await ranMessages(web)
        XCTAssertEqual(messages, "[]|", "no refused frame ran its script")
        XCTAssertFalse(served.contains("/r1/export/evil.html"), "no refused frame ever loaded its page: \(served)")
        XCTAssertEqual(beacon.hits, 0)
        // WebKit asks about every frame as it is inserted, before any script runs; the policy lets through only the frames
        // still in the page when it decides.
        XCTAssertEqual(viewer.allowedSubframes, Array(repeating: "about:srcdoc", count: 4), "good, spaced, h and i, once each; asked \(viewer.askedSubframes)")
        XCTAssertEqual(viewer.startedSubframes, Array(repeating: "about:srcdoc", count: 4), "the frame loads that started")
        XCTAssertEqual(viewer.committedSubframes, Array(repeating: "about:srcdoc", count: 4), "the frame loads that committed")
    }

    /// Review E-1: page script cannot turn the refusal off. It runs in its own content world, so the page's prototypes are
    /// not its prototypes. Each tamper runs first; then a same-origin, script-running frame is added to the page and to a
    /// shadow root, and neither runs.
    func testThePageCannotTurnTheFrameRefusalOff() async throws {
        let tampers = [
            "remove": "Element.prototype.remove = function () {}; Node.prototype.removeChild = function () {};",
            "matches": "Element.prototype.matches = () => false; Element.prototype.hasAttribute = () => true; Element.prototype.getAttribute = () => '';",
            "iterator": "Array.prototype[Symbol.iterator] = function* () {}; NodeList.prototype[Symbol.iterator] = function* () {};",
            "observe": "MutationObserver.prototype.observe = function () {}; MutationObserver.prototype.disconnect = function () {}; Element.prototype.querySelectorAll = () => [];",
            "call": "Function.prototype.call = function () {}; Function.prototype.apply = function () {}; Reflect.apply = function () {};",
        ]
        for (name, tamper) in tampers.sorted(by: { $0.key < $1.key }) {
            let page = """
                <!doctype html><html><head>\(Self.listen)</head><body><script src="tamper.js"></script></body></html>
                """
            let script = """
                window.fdCount = () => document.getElementsByTagName('iframe').length + (window.fdRoot ? window.fdRoot.childElementCount : 0);
                \(tamper)
                const ran = (id) => `<script>parent.postMessage('ran:${id}', '*'); parent.document.body.dataset.ran = '${id}';<\\/script>`;
                const f = document.createElement('iframe'); f.setAttribute('sandbox', 'allow-scripts allow-same-origin'); f.srcdoc = ran('light'); document.body.append(f);
                const host = document.createElement('div'); document.body.append(host);
                window.fdRoot = host.attachShadow({ mode: 'closed' });
                const g = document.createElement('iframe'); g.setAttribute('sandbox', 'allow-scripts allow-same-origin'); g.srcdoc = ran('shadow');
                window.fdRoot.append(g);
                """
            let (handler, _) = try handler(extra: ["export/index.html": Data(page.utf8), "export/tamper.js": Data(script.utf8)])
            let (web, viewer) = try await open(VisualSchemeHandler.url(visualID: "comp", revision: 1, path: "export/index.html"), handler)
            try await Task.sleep(for: .seconds(1))
            let messages = try await ranMessages(web)
            XCTAssertEqual(messages, "[]|", "\(name): the frame's script never ran")
            let count = try await web.evaluateJavaScript("String(window.fdCount())") as? String
            XCTAssertEqual(count, "0", "\(name): both frames were removed")
            XCTAssertEqual(viewer.committedSubframes, [], "\(name): no frame load committed")
        }
    }

    /// Review E-2: the ways to make a shadow root without `attachShadow` are closed before page script runs. `setHTMLUnsafe`
    /// (on an element and on a shadow root) and `Document.parseHTMLUnsafe` parse without declarative shadow roots, and
    /// `document.write` does nothing. A frame written through any of them is refused like any other.
    func testShadowRootsMadeWithoutAttachShadowAreClosed() async throws {
        let frame = #"<iframe sandbox="allow-scripts allow-same-origin" srcdoc="${ran(ID)}"></iframe>"#
        func dsd(_ id: String) -> String { "`<div class=\"host\"><template shadowrootmode=\"closed\">\(frame.replacingOccurrences(of: "ID", with: "'\(id)'"))</template></div>`" }
        let script = """
            const ran = (id) => `<script>parent.postMessage('ran:${id}', '*'); parent.document.body.dataset.ran = '${id}';<\\/script>`;
            const out = {};
            const a = document.createElement('div'); document.body.append(a);
            out.setHTMLUnsafe = typeof a.setHTMLUnsafe;
            if (a.setHTMLUnsafe) a.setHTMLUnsafe(\(dsd("element")));
            const b = document.createElement('div'); document.body.append(b);
            const root = b.attachShadow({ mode: 'open' });
            if (root.setHTMLUnsafe) root.setHTMLUnsafe(\(dsd("shadowroot")));
            if (Document.parseHTMLUnsafe) {
              const parsed = Document.parseHTMLUnsafe(\(dsd("parsed")));
              document.body.append(...parsed.body.childNodes);
            }
            setTimeout(() => { document.write(\(dsd("write"))); document.writeln(\(dsd("writeln"))); window.fdAfterWrite = 'kept'; }, 200);
            window.fdOut = out;
            """
        let page = "<!doctype html><html><head>\(Self.listen)</head><body><script src=\"shadow.js\"></script></body></html>"
        let (handler, _) = try handler(extra: ["export/index.html": Data(page.utf8), "export/shadow.js": Data(script.utf8)])
        let (web, viewer) = try await open(VisualSchemeHandler.url(visualID: "comp", revision: 1, path: "export/index.html"), handler)
        try await Task.sleep(for: .seconds(1.5))
        let messages = try await ranMessages(web)
        XCTAssertEqual(messages, "[]|", "no frame written through these ran")
        let kept = try await web.evaluateJavaScript("String(window.fdAfterWrite) + ':' + typeof window.fdOut") as? String
        XCTAssertEqual(kept, "kept:object", "document.write after load did not replace the page")
        let hosts = try await web.evaluateJavaScript("[...document.querySelectorAll('.host')].map(h => h.shadowRoot ? 'shadow' : 'none').join(',')") as? String
        XCTAssertFalse(hosts?.contains("shadow") ?? true, "no declarative shadow root was made: \(hosts ?? "nil")")
        XCTAssertEqual(viewer.committedSubframes, [])
    }

    /// Review E-2, the last layer: a closed declarative shadow root written in the page's own HTML is not seen by the refusal,
    /// and a script-running frame in it runs. It still loads no URL and reaches nothing: the response policy (`frame-src
    /// 'none'`, which stops a frame `src` before it is a navigation), the navigation rule behind it, the rule list and
    /// `connect-src` hold whatever the DOM layer misses.
    func testAFrameInAClosedShadowRootInThePagesOwnHTMLStillReachesNothing() async throws {
        let beacon = try VisualScriptTests.Beacon()
        try await beacon.start()
        defer { beacon.stop() }
        let u = "http://127.0.0.1:\(beacon.port)"
        let evil = "fdvisual://comp/r1/export/evil.html"
        let inside = "<script>parent.postMessage(&#39;ran:closed&#39;, &#39;*&#39;); fetch(&#39;\(u)/fetch&#39;).catch(() => {}); new Image().src = &#39;\(u)/img&#39;;</script><img src=&#39;\(u)/img2&#39;>"
        let page = """
            <!doctype html><html><head>\(Self.listen)</head><body>
            <div><template shadowrootmode="closed">
            <iframe src="\(u)/src"></iframe><iframe src="\(evil)"></iframe>
            <iframe sandbox="allow-scripts allow-same-origin" srcdoc="\(inside)"></iframe>
            </template></div>
            </body></html>
            """
        var served: [String] = []
        let (handler, _) = try handler(extra: ["export/index.html": Data(page.utf8), "export/evil.html": Data("<p>evil</p>".utf8)],
                                       served: { served.append($0.path) })
        let (web, viewer) = try await open(VisualSchemeHandler.url(visualID: "comp", revision: 1, path: "export/index.html"), handler)
        try await Task.sleep(for: .seconds(2))
        // The root was made (no template is left) and the residual is real: the script-running srcdoc in it ran.
        let shape = try await web.evaluateJavaScript("document.querySelectorAll('template').length + ':' + JSON.stringify(window.fdRan)") as? String
        XCTAssertEqual(shape, #"0:["ran:closed"]"#, "the closed root exists and its srcdoc frame ran")
        XCTAssertEqual(beacon.hits, 0, "nothing in it reached the network")
        XCTAssertFalse(served.contains("/r1/export/evil.html"), "the fdvisual src frame loaded nothing: \(served)")
        // The two src frames never got as far as a navigation: the response policy's frame-src 'none' stops them in the page.
        XCTAssertEqual(viewer.askedSubframes, ["about:srcdoc"], "only the srcdoc frame asked to load")
        XCTAssertEqual(viewer.committedSubframes, ["about:srcdoc"])
    }

    /// Review E-8: a frame's load goes ahead only when the frame-presence check answers that the frame is there. Every
    /// error, and any other answer, cancels it; the top frame's loads never ask.
    func testAFrameLoadIsCancelledUnlessThePresenceCheckSaysTheFrameIsThere() {
        func decided(main: Bool?, url: String = "about:srcdoc", _ answer: Result<Any, any Error>?) -> (Bool?, Int) {
            var decision: Bool?, asked = 0
            VisualWebConfig.decide(url: URL(string: url), targetIsMainFrame: main, check: { reply in
                asked += 1
                if let answer { reply(answer) }
            }) { decision = $0 }
            return (decision, asked)
        }
        let errors: [(String, any Error)] = [
            ("javaScriptExceptionOccurred", WKError(.javaScriptExceptionOccurred)),
            ("javaScriptResultTypeIsUnsupported", WKError(.javaScriptResultTypeIsUnsupported)),
            ("javaScriptInvalidFrameTarget", WKError(.javaScriptInvalidFrameTarget)),
            ("webContentProcessTerminated", WKError(.webContentProcessTerminated)),
            ("unknown", WKError(.unknown)),
            ("not a WKError", URLError(.cancelled)),
        ]
        for (name, error) in errors {
            XCTAssertEqual(decided(main: false, .failure(error)).0, false, "\(name) cancels the frame's load")
        }
        XCTAssertEqual(decided(main: false, .success(VisualWebConfig.framePresent)).0, true, "the frame is there")
        for other: Any in [NSNull(), 1, true, "absent", ""] {
            XCTAssertEqual(decided(main: false, .success(other)).0, false, "an answer other than present (\(other)) cancels")
        }
        XCTAssertEqual(decided(main: nil, .success(VisualWebConfig.framePresent)).0, false, "no target frame")
        XCTAssertEqual(decided(main: false, url: "fdvisual://comp/r1/export/home@phone.html", .success(VisualWebConfig.framePresent)).0, false,
                       "the rule refuses before any check")
        let top = decided(main: true, url: "fdvisual://comp/r1/export/player.html", nil)
        XCTAssertEqual(top.0, true); XCTAssertEqual(top.1, 0, "the top frame is not asked")
    }

    /// The rule the coordinator applies, decision by decision.
    func testTheNavigationRuleAdmitsSrcdocOnlyInAFrameAndOurSchemeOnlyAtTheTop() {
        func ok(_ s: String?, _ main: Bool?) -> Bool { VisualSchemeHandler.allowsNavigation(to: s.flatMap(URL.init(string:)), targetIsMainFrame: main) }
        XCTAssertTrue(ok("fdvisual://comp/r1/export/player.html?size=phone#home", true))
        XCTAssertTrue(ok("about:blank", true))
        XCTAssertTrue(ok("about:srcdoc", false))
        XCTAssertTrue(ok("about:blank", false))
        XCTAssertFalse(ok("about:srcdoc", true), "the top frame never becomes a srcdoc")
        XCTAssertFalse(ok("fdvisual://comp/r1/export/home@phone.html", false), "a frame with src, even our own scheme")
        XCTAssertFalse(ok("about:srcdoc", nil), "a new window")
        XCTAssertFalse(ok("fdvisual://comp/r1/export/player.html", nil))
        for bad in ["http://127.0.0.1/x", "https://example.com", "data:text/html,hi", "javascript:alert(1)", "file:///etc/passwd", "about:srcdoc#x", "about:other"] {
            XCTAssertFalse(ok(bad, true), bad)
            XCTAssertFalse(ok(bad, false), bad)
        }
        XCTAssertFalse(ok(nil, true))
        XCTAssertFalse(ok(nil, false))
    }

    /// A tap at `point` in the page: whatever the page hit-tests there (not an element handle) gets the pointer, mouse and
    /// click sequence a touch produces. A unit test cannot synthesize a UITouch, so this is as close as it gets.
    private func tap(_ web: WKWebView, at point: CGPoint) async throws {
        let clicked = try await text(web, """
            const el = document.elementFromPoint(\(point.x), \(point.y));
            if (!el) return 'nothing';
            for (const type of ['pointerdown', 'mousedown', 'pointerup', 'mouseup'])
              el.dispatchEvent(new (type.startsWith('pointer') ? PointerEvent : MouseEvent)(type, { bubbles: true, cancelable: true, clientX: \(point.x), clientY: \(point.y) }));
            el.click();
            return el.closest('[data-node-id]')?.dataset.nodeId ?? el.tagName;
            """)
        XCTAssertEqual(clicked, "home-go", "the point is on the control")
    }
}
