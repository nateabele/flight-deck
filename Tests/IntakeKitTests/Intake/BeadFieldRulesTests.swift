import Foundation
import XCTest
@testable import IntakeKit

/// br's field rules, held before release (2026-12-22: "Multi-Line Expression Templates" made one
/// task of 52 and stopped, because 38 carried the label `mlt/editor` or `mlt/render`).
final class BeadFieldRulesTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 0)
    private let open = Precondition(status: "open", assignee: nil)
    private let graph = GraphSnapshot(beads: ["b1": BeadSnapshot(id: "b1", title: "one", status: "open")], edges: [])

    private func task(_ t: String, labels: [String] = [], priority: Int = 2, title: String? = nil, type: String = "task") -> ChangeOp {
        .createBead(NewBead(tempId: t, title: title ?? t, type: type, priority: priority, description: "d", labels: labels))
    }

    // MARK: - The rules, as br 0.6.0 answers them

    func testLabelsBrRefusesAreNamedWithTheReason() {
        for good in ["mlt-editor", "area:editor", "A_b-1", "1", ":", String(repeating: "a", count: 50)] {
            XCTAssertNil(BeadFieldRules.labelProblem(good), good)
        }
        XCTAssertEqual(BeadFieldRules.labelProblem("mlt/editor"),
                       "the label \u{201C}mlt/editor\u{201D} contains \u{201C}/\u{201D}; a label may use only letters, digits, -, _ and : (for example \u{201C}mlt-editor\u{201D})")
        XCTAssertNotNil(BeadFieldRules.labelProblem("a b")?.range(of: "contains a space"))
        XCTAssertNotNil(BeadFieldRules.labelProblem("é"), "br's alphanumeric is ASCII")
        XCTAssertNotNil(BeadFieldRules.labelProblem("a.b"))
        XCTAssertNotNil(BeadFieldRules.labelProblem(String(repeating: "a", count: 51))?.range(of: "allows 50"))
        XCTAssertNotNil(BeadFieldRules.labelProblem(""))
    }

    func testNormalizedLabelsAreWhatBrTakes() {
        XCTAssertEqual(BeadFieldRules.normalizedLabel("mlt/editor"), "mlt-editor")
        XCTAssertEqual(BeadFieldRules.normalizedLabel("UI polish"), "UI-polish")
        XCTAssertEqual(BeadFieldRules.normalizedLabel("a / b"), "a-b")
        XCTAssertEqual(BeadFieldRules.normalizedLabel("a - b"), "a-b")
        XCTAssertEqual(BeadFieldRules.normalizedLabel("/lead/"), "lead")
        XCTAssertEqual(BeadFieldRules.normalizedLabel("area:editor"), "area:editor")
        XCTAssertEqual(BeadFieldRules.normalizedLabel("éé"), nil)
        XCTAssertEqual(BeadFieldRules.normalizedLabel(String(repeating: "a", count: 60))?.count, 50)
        XCTAssertEqual(BeadFieldRules.normalizedLabels(["mlt/editor", "mlt-editor", "contract", "///"]), ["mlt-editor", "contract"])
        for raw in ["mlt/editor", "a b c", "x.y.z", "-lead", String(repeating: "a/", count: 40)] {
            if let n = BeadFieldRules.normalizedLabel(raw) { XCTAssertNil(BeadFieldRules.labelProblem(n), raw) }
        }
    }

    func testTitlePriorityTypeAndEstimateFollowBr() {
        XCTAssertNil(BeadFieldRules.titleProblem(String(repeating: "é", count: 500)), "characters, not bytes")
        XCTAssertNotNil(BeadFieldRules.titleProblem(String(repeating: "a", count: 501)))
        XCTAssertNotNil(BeadFieldRules.titleProblem("   "))
        XCTAssertNil(BeadFieldRules.priorityProblem(0)); XCTAssertNil(BeadFieldRules.priorityProblem(4))
        XCTAssertNotNil(BeadFieldRules.priorityProblem(5)); XCTAssertNotNil(BeadFieldRules.priorityProblem(-1))
        XCTAssertNil(BeadFieldRules.typeProblem("my custom type"))
        XCTAssertNotNil(BeadFieldRules.typeProblem(String(repeating: "t", count: 51)))
        XCTAssertNil(BeadFieldRules.estimateProblem(0)); XCTAssertNotNil(BeadFieldRules.estimateProblem(-5))
    }

    func testProblemsNameEveryRefusedFieldByTask() {
        let ops: [ChangeOp] = [
            task("n1", labels: ["mlt/editor"]), task("n2", priority: 7, title: "Seven"),
            .editBead(id: "b1", set: FieldSet(title: String(repeating: "x", count: 600)), pre: open, delivery: nil),
            .followUp(tempId: "f", of: "b1", title: "ok", description: "d", pre: open, estimateMinutes: -1),
            task("n3", labels: ["fine"]),
        ]
        let problems = BeadFieldRules.problems(in: ops)
        XCTAssertEqual(problems.map(\.op), [0, 1, 2, 3])
        XCTAssertEqual(problems.map(\.field), ["labels", "priority", "title", "estimate"])
        XCTAssertEqual(problems[1].message, "\u{201C}Seven\u{201D}: priority 7 is out of range; the task tracker takes 0 to 4")
    }

    /// br's parser reads a separate value starting with `-` as an option: a markdown list in a
    /// description failed with "a value is required for '--description'".
    func testAValueStartingWithADashGoesAttached() {
        XCTAssertEqual(BeadFieldRules.option("--description", "text"), ["--description", "text"])
        XCTAssertEqual(BeadFieldRules.option("--description", "- item"), ["--description=- item"])
        XCTAssertEqual(BeadFieldRules.option("-t", "-x"), ["--type=-x"])
        XCTAssertEqual(BeadFieldRules.option("-l", "-a,b"), ["--labels=-a,b"])
    }

    // MARK: - Planning

    func testThePlannerIsToldTheLabelRule() {
        let rules = Triage.changeSetRulesText(observedAt: t0)
        XCTAssertTrue(rules.contains("A label uses only letters"), rules)
        XCTAssertTrue(rules.contains("never `area/editor`"))
        XCTAssertTrue(rules.contains("0\n  (highest) to 4") || rules.contains("(highest) to 4"))
    }

    /// The encoder's labels are rewritten, with one warning per label, on every op: also on a plan
    /// an earlier round accepted, which is how the 52-task plan reached release.
    func testValidationRewritesLabelsBrRefusesAndSaysSo() throws {
        let cs = ChangeSet(graphObservedAt: t0, ops: [
            task("n1", labels: ["mlt/editor", "contract"]), task("n2", labels: ["mlt/editor"]),
            task("n3", labels: ["mlt/render"]), task("n4", labels: ["ok"])])
        for accepted in [nil, cs] {
            let v = try ChangeSetValidator.validate(cs, against: graph, accepted: accepted).get()
            let labels = v.changeSet.ops.map { op -> [String] in if case .createBead(let b) = op { b.labels } else { [] } }
            XCTAssertEqual(labels, [["mlt-editor", "contract"], ["mlt-editor"], ["mlt-render"], ["ok"]])
            XCTAssertEqual(v.warnings.count, 2)
            XCTAssertTrue(v.warnings[0].hasPrefix("The label \u{201C}mlt/editor\u{201D} on 2 tasks becomes \u{201C}mlt-editor\u{201D}"), v.warnings[0])
        }
    }

    /// A round that writes a field br refuses goes back for correction, in the schema's words; an
    /// op an earlier round accepted is left to the release gate, so the review still reads.
    func testAWrittenOpWithAFieldBrRefusesFailsValidation() {
        let bad = task("n1", priority: 9)
        let cs = ChangeSet(graphObservedAt: t0, ops: [bad])
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph).fieldErrors,
                       [.beadFieldRefused(op: 0, field: "priority", reason: "priority 9 is out of range; the task tracker takes 0 to 4")])
        XCTAssertTrue(ValidationError.beadFieldRefused(op: 0, field: "priority", reason: "r").message.contains("`priority`"))
        XCTAssertEqual(ChangeSetValidator.validate(cs, against: graph, accepted: cs).fieldErrors, [])
    }

    // MARK: - Review edits

    func testAReviewEditBrWouldRefuseIsRefusedWithTheReason() {
        var r = ReviewAmendments(base: ChangeSet(graphObservedAt: t0, ops: [
            task("n1"), .editBead(id: "b1", set: FieldSet(title: "x"), pre: open, delivery: nil)]), patch: nil)
        func refusal(_ field: TaskSet.Field, _ value: String, at i: Int = 0) -> String? {
            do { try r.set(field, to: value, at: i); return nil } catch { return error.message }
        }
        XCTAssertEqual(refusal(.labels, "contract, mlt/editor"),
                       "The label \u{201C}mlt/editor\u{201D} contains \u{201C}/\u{201D}; a label may use only letters, digits, -, _ and : (for example \u{201C}mlt-editor\u{201D}).")
        XCTAssertNotNil(refusal(.priority, "5"))
        XCTAssertNotNil(refusal(.priority, "9", at: 1))
        XCTAssertNotNil(refusal(.type, String(repeating: "t", count: 51)))
        XCTAssertNotNil(refusal(.title, String(repeating: "t", count: 501)))
        XCTAssertNotNil(refusal(.title, String(repeating: "t", count: 501), at: 1))
        XCTAssertEqual(r.amended.ops, r.base.ops, "a refused edit changes nothing")
        XCTAssertNil(refusal(.labels, "contract, mlt-editor, area:x"))
        guard case .createBead(let b) = r.amended.ops[0] else { return XCTFail() }
        XCTAssertEqual(b.labels, ["contract", "mlt-editor", "area:x"])
    }

    // MARK: - Resuming a partial release

    func testATaskThePartialReleaseMadeCannotBeEditedOrDropped() {
        let base = ChangeSet(graphObservedAt: t0, ops: [
            task("made"), task("left", labels: ["mlt/editor"]), .addEdge(from: .new("left"), to: .new("made"), kind: .blocks)])
        let created = ["made": "tessera-ab29"]
        let before = ReviewAmendments(base: base, patch: nil)

        var edited = before
        XCTAssertNoThrow(try edited.set(.title, to: "Renamed", at: 0))
        XCTAssertEqual(edited.touchedCreated(since: before, created: created),
                       .alreadyCreated(title: "made", id: "tessera-ab29"))
        XCTAssertTrue(ReviewEditError.alreadyCreated(title: "made", id: "tessera-ab29").message.contains("already created as tessera-ab29"))

        var dropped = before
        dropped.drop(0)
        XCTAssertNotNil(dropped.touchedCreated(since: before, created: created))

        var fixed = before
        XCTAssertNoThrow(try fixed.set(.labels, to: "mlt-editor", at: 1))
        XCTAssertNil(fixed.touchedCreated(since: before, created: created), "the rest of the plan stays editable")
        XCTAssertNil(edited.touchedCreated(since: before, created: [:]))
    }

    func testAnIntakeKeepsThePartialReleaseItFinishes() throws {
        var i = Intake(projectPath: "/p", intent: "x", createdAt: t0)
        i.state = .review
        i.priorRelease = ReleaseRecord(releasedAt: t0, appliedSteps: 1, idMap: ["t1": "tessera-ab29"], error: "create t2: exit 4: …")
        let data = try JSONEncoder().encode(i)
        XCTAssertEqual(try JSONDecoder().decode(Intake.self, from: data).priorRelease?.idMap, ["t1": "tessera-ab29"])
        var plain = i; plain.priorRelease = nil
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(plain), as: UTF8.self).contains("priorRelease"))
    }
}

private extension Result where Failure == ValidationErrors {
    var fieldErrors: [ValidationError] { if case .failure(let f) = self { f.errors } else { [] } }
}
