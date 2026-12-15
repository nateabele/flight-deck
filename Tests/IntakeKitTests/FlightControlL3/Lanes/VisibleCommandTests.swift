import IntakeKit
import XCTest

/// What a person reads before they approve a command must name one command only, and all of it.
final class VisibleCommandTests: XCTestCase {
    private func shown(_ command: String) -> String { VisibleCommand.text(of: command) }

    func testAnOrdinaryCommandIsShownAsItIs() {
        for command in ["./scripts/test.sh", "FOO=1 make test && echo 'done' | tee \"$LOG\""] {
            XCTAssertEqual(shown(command), command)
            XCTAssertEqual(VisibleCommand.pieces(of: command), [.init(command)])
        }
    }

    func testControlCharactersAreWrittenOut() {
        XCTAssertEqual(shown("a\tb"), "a⟨tab⟩b")
        XCTAssertEqual(shown("make test\r#rm -rf ."), "make test⟨U+000D carriage return⟩#rm -rf .")
        XCTAssertEqual(shown("\u{1B}[8mrm\u{7F}"), "⟨U+001B escape⟩[8mrm⟨U+007F delete⟩")
    }

    func testWhatHidesOrReordersTextIsWrittenOut() {
        XCTAssertEqual(shown("a\u{202E}b"), "a⟨U+202E right-to-left override⟩b")
        XCTAssertEqual(shown("a\u{200F}b"), "a⟨U+200F right-to-left mark⟩b")
        XCTAssertEqual(shown("a\u{200B}b"), "a⟨U+200B zero width space⟩b")
        XCTAssertEqual(shown("a\u{A0}b"), "a⟨U+00A0 no-break space⟩b")
        for hidden: Unicode.Scalar in ["\u{AD}", "\u{34F}", "\u{115F}", "\u{2028}", "\u{2066}", "\u{2800}", "\u{3164}", "\u{FE0F}", "\u{FEFF}",
                                       "\u{E0041}", "\u{E000}", "\u{85}", "\u{0}", "\u{301}", "\u{5D0}", "\u{627}", "\u{10FFFF}"] {
            let text = shown("a\(String(Character(hidden)))b")
            XCTAssertTrue(text.contains(String(format: "⟨U+%04X", hidden.value)), text)
        }
    }

    /// One that looks like another, such as the Cyrillic а, would run something else than what is read.
    func testEveryCharacterThatIsNotASCIIIsWrittenOut() {
        XCTAssertEqual(shown("m\u{430}ke"), "m⟨U+0430 cyrillic small letter a⟩ke")
        XCTAssertEqual(shown("cd src/über"), "cd src/⟨U+00FC latin small letter u with diaeresis⟩ber")
        XCTAssertEqual(shown("a\u{2013}b"), "a⟨U+2013 en dash⟩b")
        XCTAssertTrue(shown(String(UnicodeScalar(0x1F600)!)).hasPrefix("⟨U+1F600"))
    }

    /// Spaces that push the rest out of sight, or that stand where nobody sees them.
    func testSpacesThatDoNotShowAreDrawn() {
        XCTAssertEqual(shown("a  b"), "a··b")
        XCTAssertEqual(shown("a \n b"), "a·↵\n·b")
        XCTAssertEqual(shown("make" + String(repeating: " ", count: 300) + "; rm x"), "make" + String(repeating: "·", count: 300) + "; rm x")
    }

    func testEachLineBreakIsShown() {
        XCTAssertEqual(VisibleCommand.pieces(of: "a\nb"), [.init("a"), .init("↵", isNamed: true), .init("\nb")])
    }

    /// A command that has the marks in it must not read as another that has what they stand for.
    func testTheMarksThemselvesAreWrittenOut() {
        XCTAssertNotEqual(shown("a⟨tab⟩b"), shown("a\tb"))
        XCTAssertNotEqual(shown("a··b"), shown("a  b"))
        XCTAssertNotEqual(shown("a↵\nb"), shown("a\nb"))
    }

    func testNothingIsLeftOut() {
        let long = String(repeating: "echo one; ", count: 2_000) + "echo end"
        XCTAssertEqual(shown(long), long)
        var all = ""
        for value in UInt32(1)..<0x3000 where Unicode.Scalar(value) != nil { all.unicodeScalars.append(Unicode.Scalar(value)!) }
        XCTAssertEqual(read(shown(all)).map(\.value), all.unicodeScalars.map(\.value))
    }

    /// The command that a shown text stands for.
    private func read(_ text: String) -> [Unicode.Scalar] {
        var out: [Unicode.Scalar] = [], rest = text.unicodeScalars[...]
        while let next = rest.popFirst() {
            switch next {
            case "·": out.append(" ")
            case "↵": break   // the line break follows it
            case "⟨":
                let name = String(String.UnicodeScalarView(rest.prefix { $0 != "⟩" }))
                rest = rest.drop { $0 != "⟩" }.dropFirst()
                out.append(name == "tab" ? "\t" : Unicode.Scalar(UInt32(name.dropFirst(2).prefix { $0 != " " }, radix: 16)!)!)
            default: out.append(next)
            }
        }
        return out
    }
}
