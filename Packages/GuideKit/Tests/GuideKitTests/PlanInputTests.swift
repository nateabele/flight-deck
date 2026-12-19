import XCTest
@testable import GuideKit

/// `fd-guide plan` and `fd-guide keys`, which read what they are given on stdin: one short command a turn,
/// in a terminal somebody watches who has never seen one.
final class PlanInputTests: XCTestCase {
    private let text = """
        ## What it is
        A page where people order bread for Saturday.

        ## Who it’s for
        Regulars.
        ---
        My regulars | My regulars. They already know us. | They know the bakery
        Anyone nearby | Anyone nearby. I'd like new customers too.

        """

    private func refusal(_ name: String = "Bread", _ text: String, file: StaticString = #filePath, line: UInt = #line) -> String {
        do {
            _ = try PlanInput(name: name, text: text)
            XCTFail("taken", file: file, line: line)
        } catch { return (error as? StageRefusal)?.message ?? "\(error)" }
        return ""
    }

    func testThePlanAndTheKeysComeInOneText() throws {
        let input = try PlanInput(name: " Saturday Bread ", text: text)
        XCTAssertEqual(input.markdown, "# Saturday Bread\n\n## What it is\nA page where people order bread for Saturday.\n\n## Who it’s for\nRegulars.\n")
        XCTAssertEqual(input.keys, [
            GuideKey(label: "My regulars", says: "My regulars. They already know us.", note: "They know the bakery"),
            GuideKey(label: "Anyone nearby", says: "Anyone nearby. I'd like new customers too."),
        ])
        let plan = Plan(markdown: input.markdown)
        XCTAssertEqual(plan.name, "Saturday Bread")
        XCTAssertEqual(plan.sections.filter { !$0.isEmpty }.map(\.kind), [.what, .who], "a heading left out is one not settled")
    }

    func testAPlanWithoutKeysIsOne() throws {
        let input = try PlanInput(name: "Bread", text: "## What it is\nA page.\n")
        XCTAssertEqual(input.keys, [])
        XCTAssertEqual(input.markdown, "# Bread\n\n## What it is\nA page.\n")
    }

    /// An agent that writes the name above the plan as well must not give it two.
    func testTheNameIsWrittenOnce() throws {
        XCTAssertEqual(try PlanInput(name: "Bread", text: "# Bread\n\n## What it is\nA page.").markdown, "# Bread\n\n## What it is\nA page.\n")
    }

    /// A rule inside the plan is text of the plan: only the last one is followed by keys.
    func testTheLastRuleDividesThem() throws {
        let input = try PlanInput(name: "Bread", text: "## What it is\nA page.\n---\nAnd more.\n---\nYes | Yes.")
        XCTAssertTrue(input.markdown.hasSuffix("A page.\n---\nAnd more.\n"))
        XCTAssertEqual(input.keys.map(\.label), ["Yes"])
    }

    func testWhatIsRefusedSaysWhy() {
        XCTAssertEqual(refusal("", text), "Give the plan its name, as in `fd-guide plan \"Saturday Bread\"`.")
        XCTAssertEqual(refusal("Bread\nCake", text), "The plan’s name must be one line.")
        XCTAssertEqual(refusal("Bread", "\n \n"), "Write the plan on the lines after the command.")
        XCTAssertEqual(refusal("Bread", "---\nYes | Yes."), "Write the plan on the lines after the command.")
        XCTAssertEqual(refusal("Bread", "## What it is\nA page.\n---\nYes, do it."), "Write each key on a line of its own: Label | What it says | note.")
        XCTAssertEqual(refusal("Bread", "## What it is\nA page.\n---\nA | b | c | d"), "Write each key on a line of its own: Label | What it says | note.")
        XCTAssertEqual(refusal("Bread", "## What it is\nA page.\n---\nLooks right | Yes."), "“Looks right” is Flight Deck’s own button, so a key cannot be called that.", "the stage's own rules hold")
        XCTAssertEqual(refusal("Bread", "## What it is\nA page.\n---\n" + String(repeating: "Yes | Yes.\n", count: 5)), "Send at most 4 keys.")
    }

    func testKeysAlone() throws {
        XCTAssertEqual(try PlanInput.keys(in: "\nMy team | It’s for my team.\n"), [GuideKey(label: "My team", says: "It’s for my team.")])
        XCTAssertThrowsError(try PlanInput.keys(in: "\n")) {
            XCTAssertEqual(($0 as? StageRefusal)?.message, "Write each key on a line of its own: Label | What it says | note.")
        }
    }

    // MARK: The commands

    func testTheCommandsRead() throws {
        func command(_ words: String...) throws -> FDGuideCommand { try FDGuideArguments.parse(words).command }
        XCTAssertEqual(try command("plan", "Saturday Bread"), .plan(name: "Saturday Bread", ready: false))
        XCTAssertEqual(try command("plan", "Saturday Bread", "--ready"), .plan(name: "Saturday Bread", ready: true))
        XCTAssertEqual(try command("plan", "--ready", "Saturday Bread"), .plan(name: "Saturday Bread", ready: true))
        XCTAssertEqual(try command("keys"), .keysFromInput)
        XCTAssertEqual(try command("keys", #"[{"label":"Yes","says":"Yes."}]"#), .stage(.keys([GuideKey(label: "Yes", says: "Yes.")])), "the old way still works")
        XCTAssertEqual(try command("keys", "--clear"), .stage(.keys([])))
        for wrong in [["plan"], ["plan", "--ready"], ["plan", "Saturday", "Bread"], ["plan", "Bread", "--now"]] {
            XCTAssertThrowsError(try FDGuideArguments.parse(wrong)) {
                XCTAssertEqual(($0 as? StageRefusal)?.message, "Run `fd-guide plan` with the product’s name in quotes, and --ready when it waits for approval.")
            }
        }
    }

    // MARK: Writing it

    func testThePlanIsWrittenWholeAndOnlyWhenItChanged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("plan input \(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let project = GuideProject(root: root), first = try PlanInput(name: "Bread", text: text)
        try Brief.write(first.markdown, in: project)
        XCTAssertEqual(try String(contentsOf: project.briefURL, encoding: .utf8), first.markdown, "its folder is made for it")
        try Brief.confirm(in: project, via: "test", now: Date())
        func file() throws -> NSNumber? { try FileManager.default.attributesOfItem(atPath: project.briefURL.path)[.systemFileNumber] as? NSNumber }
        let before = try file()
        try Brief.write(first.markdown, in: project)
        XCTAssertEqual(try file(), before)
        XCTAssertTrue(Brief.state(in: project).isConfirmed)
        try Brief.write(first.markdown + "\nMore.\n", in: project)
        XCTAssertEqual(Brief.state(in: project).label, "stale")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: project.guideDirectory.path).sorted(), ["direction.confirmed.json", "direction.md"])
    }

    // MARK: The first question

    func testTheOpeningKeysAreKeysLikeAnyOther() throws {
        XCTAssertEqual(try StageRules.check(.keys(StageRules.openingKeys)), .keys(StageRules.openingKeys))
        // "A small business" and "An event" were guesses at a person who had said nothing yet.
        XCTAssertEqual(StageRules.openingKeys.map(\.label), ["Help me find an idea"])
    }
}
