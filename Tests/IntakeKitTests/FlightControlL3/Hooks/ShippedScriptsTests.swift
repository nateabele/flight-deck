import XCTest
@testable import IntakeKit

/// A project gets a newer script of Flight Deck's only if the older one is still known. So no text that
/// was ever shipped may be forgotten.
final class ShippedScriptsTests: XCTestCase {
    /// Add to these. Never change or take out a line.
    private let guards: Set<String> = ["53c2b8efef888ef6df42194d01bddfb9a423b72c37b48e62e9bd2872c87e51d4"]
    private let runners: Set<String> = ["db8b3508efef6daf1f6dae6ccd07d7b898453f75b207af7d00ed8cfcc30c8f8b", "55f2a821e936139a6baca8a297a1aec994233934ac748454f3f714ab6fb935b9",
                                        "ad4ef43630218d2d731e2cd2a0ad4fec74c302a888c12519af31506b43225c0a", "8c9d86debfda8572338df2f21b5d9c0286d838811643dce98da7122f528248b3"]
    private let dispatchers: Set<String> = ["3d9d47178c84e71e66a2314ad0873e4a165cb76287d59bc79259e923c311c14d", "e2207fe8e1d48e8957f9f036c0f0b080c9f29c29887648e8141b5def4b68c3e8",
                                            "094af163bb2eb24838176cf8f69805439d9af4e24d1f3682e436a1e7582dbda8",
                                            "8d2ffd9e1668cba9a71d6195b53cbbda52a285661bd9a6ee24fab8e8f273ee87", "2b0bf49ffc036aeb95b1b8411d4ecfd98d3548644cf898804b748e804ca4aed5",
                                            "11699750c1d8712e4075c75158e84992f617a3f5a427e8802232bbf738888c37"]

    func testEveryScriptThatWasEverShippedIsKnown() {
        func check(_ now: [String: String?], _ ever: Set<String>, _ known: Set<String>, line: UInt = #line) {
            for (what, digest) in now {
                XCTAssertTrue(known.contains(digest ?? ""), "The text of \(what) has changed. Add \"\(digest ?? "?")\" to ShippedScripts.all and to this test, and keep the old ones.", line: line)
            }
            XCTAssertEqual(known, ever, "ShippedScripts.all and this test must list the same digests: every one there ever was.", line: line)
        }
        check(["the commit guard": ShippedScripts.digest(HookScripts.commitGuard)], guards, ShippedScripts.all.guards)
        check(["the pre-commit runner": ShippedScripts.digest(HookScripts.runner("pre-commit")),
               "the pre-push runner": ShippedScripts.digest(HookScripts.runner("pre-push"))], runners, ShippedScripts.all.runners)
        var now: [String: String?] = [:]
        for hook in HookScripts.clientHooks + HookScripts.rareHooks + ["nightly", "lint all"] {
            for folder in ["/r/.githooks", ".githooks", "/it's a 'path'/with spaces"] {
                let data = HookScripts.dispatcher(hook, original: folder)
                now["the \(hook) dispatcher to \(folder)"] = ShippedScripts.dispatcherDigest(data, hook: hook)
                XCTAssertEqual(HookScripts.target(of: data, hook: hook), folder, hook)
            }
        }
        check(now, dispatchers, ShippedScripts.all.dispatchers)
    }

    func testAnEditedCopyIsNotKnown() {
        func edited(_ data: Data) -> Data { data + Data("echo hello\n".utf8) }
        XCTAssertTrue(ShippedScripts.all.isGuard(HookScripts.commitGuard))
        XCTAssertFalse(ShippedScripts.all.isGuard(edited(HookScripts.commitGuard)))
        XCTAssertTrue(ShippedScripts.all.isRunner(HookScripts.runner("pre-push")))
        XCTAssertFalse(ShippedScripts.all.isRunner(edited(HookScripts.runner("pre-push"))))
        let dispatcher = HookScripts.dispatcher("pre-commit", original: "/r/.githooks")
        XCTAssertTrue(ShippedScripts.all.isDispatcher(dispatcher, hook: "pre-commit"))
        XCTAssertFalse(ShippedScripts.all.isDispatcher(edited(dispatcher), hook: "pre-commit"))
        XCTAssertFalse(ShippedScripts.all.isDispatcher(dispatcher, hook: "pre-push"))
        XCTAssertFalse(ShippedScripts.all.isDispatcher(Data("#!/bin/sh\nhook='/x'/pre-commit\n".utf8), hook: "pre-commit"))
    }
}
