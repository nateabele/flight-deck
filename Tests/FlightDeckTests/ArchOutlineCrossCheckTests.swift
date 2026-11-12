import XCTest
import FleetKit
import IntakeKit

/// `ArchOutline` / `ArchBlock` (FleetKit, drawn by the viewer) and `PlanArchKeys` (IntakeKit, used
/// by `ChangeSetValidator`) cannot share code, because IntakeKit does not import FleetKit. They
/// must still agree on every plan's entry keys, or the validator would drop refs the viewer
/// shows. This test sees both modules and pins them to the same plans.
final class ArchOutlineCrossCheckTests: XCTestCase {
    private func sample() throws -> String {
        let url = try XCTUnwrap(Bundle(for: Self.self).url(
            forResource: "mockup-sample", withExtension: "fd-arch.txt", subdirectory: "Fixtures/Arch"))
        return try String(contentsOf: url, encoding: .utf8)
    }

    private func fenced(_ body: String) -> String { "# Plan\n\n```fd-arch\n\(body)\n```\n" }

    private let bodies: [String] = [
        "a/b.mts\n  + func executeAction(x, y)\n  + class ResourceCache\n  + const MAX: number = 3\n  + type T = string",
        "a.mts\n  * class C\n    * method m(x)\n    + field f: number\n    > method old → new\n  * method Client.list(x)",
        "a.mts\n  * class Client\n    * method Client.list(x)",
        "a.mts\n  * class Outer\n    + class Inner\n      + method go()",
        "a.mts\n  > func oldName(x) → newName(x)\n  > class A -> B\n  > class C",
        "> packages/a → packages/b", "packages/server", "src/client.mts", "Package.swift", ".github", "v1.",
        "packages/x\n  + func f()", "+ func f()", "+", "",
        "packages/x\n  a.mts\n    + func f()\n  b.mts\n    + func f()",
        "a.mts\n\n\t+ func f() — says -- more\n\t\t+ X.y()\n    * func g() -- note",
        "a.mts\n  ? func f()\n  ~ g\n  +h\n  +  spaced\n  + func real()",
        "a.mts\n  * func f(a)\n    params:\n      + a: number\n    returns: A → B\n    calls:\n      + X.y()",
        "a.mts\n  * func f()\n    returns: A → B\n      + func inner()",
        "a.mts\n  * func f()\n    returns:\n      + func inner()",
        "params:\ncalls:\nreturns: X",
        "packages/x\n  params:\n    notamodule.mts\n  + func f()",
        "      a.mts\n  b.mts\nc.mts",
        "    src/a.mts\n      + func f()\n  src/b.mts",
        "a.mts\n + func f()\n     + X.y()\n   + func g()",
        "a.mts\r\n  + func f()   \r\n    + X.y()\r\n",
        "a.mts\n  + func\n  + func   \n  + class {weird}\n  + const $x = 1\n  + method a.b.c(x)",
        "a.mts\n  + function go(x)\n  + init(x)\n  + protocol P\n  + extension E\n  + trait T\n  + impl I\n  + let l\n  + var v\n  + case c\n  + struct S\n  + enum E2\n  + interface I2",
        "a.mts\n  + class A\n    calls:\n      + func nested()\n    params:\n      + p: number",
        "pkg\n  returns: A\n    returns: B\n      x.mts\n        + func h()",
        "packages/a\n  src/index.ts\n    + func f()\npackages/b/\n  /src/index.ts\n    + func f()",
        "> packages/a → packages/b\n  src/x.ts\n    + class C",
        "a.mts\n" + (1...200).map { String(repeating: " ", count: $0) + "+ class C\($0)" }.joined(separator: "\n"),
        "> a.mts → b.mts\n  + func f()",
        "a.mts → b.mts",
        "> src/x → src/y.mts",
    ]

    func testBothCopiesAgreeOnTheKeysOfEveryBody() throws {
        for body in bodies + [try sample()] {
            XCTAssertEqual(ArchOutline.parse(body).keys, PlanArchKeys.keys(in: fenced(body)), body)
        }
    }

    func testTheyAgreeOnTheMockupSamplesKeysAndTheirCount() throws {
        let keys = PlanArchKeys.keys(in: fenced(try sample()))
        XCTAssertEqual(keys, ArchOutline.parse(try sample()).keys)
        XCTAssertEqual(keys.count, 22)
    }

    private let plans: [String] = [
        "no block", "",
        "```fd-arch\na.mts\n```\n\n```fd-arch\nb.mts\n  + func f()\n```",
        "```swift\na.mts\n```\n\n```fd-visual id=a\nb.mts\n```\n\n```fd-archx\nc.mts\n```\n\n```FD-ARCH\nd.mts\n```",
        "````markdown\n```fd-arch\na.mts\n```\n````\n\n~~~\n```fd-arch\nb.mts\n```\n~~~\n\n```fd-arch\nreal.mts\n```",
        "````fd-arch\na.mts\n```\n  + func inside()\n````\n\n~~~fd-arch\nb.mts\n~~~",
        "```fd-arch\na.mts\n```swift\n  + func f()\n```",
        "```fd-arch `x`\na.mts\n```",
        "    ```fd-arch\na.mts\n```", "   ```fd-arch\na.mts\n   ```",
        "text\n```fd-arch\na.mts\n  + func f()", "```fd-arch",
        "x\r\n```fd-arch\r\na.mts\r\n  + func f()\r\n```\r\nend",
        "```fd-arch extra words\na.mts\n```", "```fd-arch\tx\na.mts\n```",
    ]

    func testBothCopiesAgreeOnEveryPlansBlocksAndKeys() {
        for plan in plans {
            XCTAssertEqual(ArchOutline.keys(inPlan: plan), PlanArchKeys.keys(in: plan), plan)
        }
    }

    func testBothCopiesAgreeOnWhichInfoStringsAreArchBlocks() {
        for info in ["fd-arch", "fd-arch extra", "fd-arch\tx", "", "swift", "fd-archx", "fd-arch-2", "FD-ARCH", "fd-visual", "x fd-arch"] {
            XCTAssertEqual(ArchBlock.isArchInfo(info), PlanArchKeys.isArchInfo(info), info)
        }
    }

    /// The viewer's and the validator's key sets must also agree on what a plan with several blocks cites.
    func testASamplePlanWithProseAroundTheBlock() throws {
        let plan = "# Approach\n\nProse.\n\n```fd-arch\n\(try sample())\n```\n\n## Tasks\n\n- one\n"
        XCTAssertEqual(ArchOutline.keys(inPlan: plan), PlanArchKeys.keys(in: plan))
        XCTAssertEqual(ArchOutline.keys(inPlan: plan).count, 22)
    }
}
