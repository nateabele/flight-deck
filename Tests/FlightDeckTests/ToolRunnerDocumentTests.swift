import XCTest
import IntakeKit
@testable import FlightDeck

/// ⌘O in the bookmark reader: the editor's tool opens the document shown, not the session's
/// folder under it; every other tool is left alone.
@MainActor
final class ToolRunnerDocumentTests: XCTestCase {
    private let context = ToolContext(workingDirectory: "/repo/worktree", projectPath: "/repo", projectName: "repo",
                                      sessionTitle: "t", agent: .claude, conversationID: UUID())
    private let editor = Preferences.defaultTools(terminalCommand: "open -b com.apple.Terminal ${cwd}")[0]
    private let terminal = Preferences.defaultTools(terminalCommand: "open -b com.apple.Terminal ${cwd}")[1]
    private let document = URL(fileURLWithPath: "/docs/My Plan.md")

    func testTheEditorOpensTheShownDocument() {
        let (aimed, directory) = ToolRunner.aimed(editor, at: document, from: context)
        XCTAssertEqual(ToolTemplate.expand(editor.command, in: aimed), "$EDITOR '/docs/My Plan.md'")
        XCTAssertEqual(directory, "/docs")
    }

    func testWithNoDocumentTheEditorOpensTheSessionFolder() {
        let (aimed, directory) = ToolRunner.aimed(editor, at: nil, from: context)
        XCTAssertEqual(aimed, context)
        XCTAssertEqual(directory, "/repo/worktree")
    }

    func testOtherToolsIgnoreTheDocument() {
        let (aimed, directory) = ToolRunner.aimed(terminal, at: document, from: context)
        XCTAssertEqual(aimed, context)
        XCTAssertEqual(directory, "/repo/worktree")
    }
}
