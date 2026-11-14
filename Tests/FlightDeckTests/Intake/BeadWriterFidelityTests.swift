import XCTest
import IntakeKit
@testable import FlightDeck

@MainActor
final class BeadWriterFidelityTests: XCTestCase {
    private func descriptionArg(_ r: RecordingRunner) -> String? {
        guard let call = r.calls.first(where: { $0.dropFirst().first == "create" }),
              let i = call.firstIndex(of: "--description") else { return nil }
        return call[i + 1]
    }

    func testACitedVisualAddsTheFidelitySection() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let w = BeadWriter(runner: r, actor: "a", planSlug: "my-plan")
        let bead = NewBead(tempId: "n1", title: "T", description: "Build it.",
                           visualRefs: [VisualRef(visualID: "pairing", states: ["default", "error"])])
        let out = await w.apply([.create(bead)], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertEqual(descriptionArg(r), """
        Build it.

        Fidelity references (implement to match; don't redesign):
        - docs/plans/my-plan/visuals/pairing/ \u{2014} states: default, error
        """)
    }

    private func contextArg(_ r: RecordingRunner) -> String? {
        guard let call = r.calls.first(where: { $0.dropFirst().first == "create" }),
              let i = call.firstIndex(of: "--agent-context") else { return nil }
        return call[i + 1]
    }

    /// Architecture refs go into the task's `agent_context` (`flight_deck.architecture`), never
    /// into the description, and read back from there.
    func testCitedArchEntriesGoIntoTheAgentContextNotTheDescription() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let bead = NewBead(tempId: "n1", title: "T", description: "Build it.", archRefs: ["src/a.mts#f", "packages/server"])
        let out = await BeadWriter(runner: r, actor: "a", planSlug: nil).apply([.create(bead)], project: "/p")
        XCTAssertNil(out.error)
        XCTAssertEqual(descriptionArg(r), "Build it.")
        XCTAssertEqual(ArchReferences.refs(inAgentContext: contextArg(r)), ["src/a.mts#f", "packages/server"])
    }

    /// A routed task's execution block and its refs share one `agent_context`.
    func testArchRefsMergeWithTheExecutionBlock() async throws {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        let bead = NewBead(tempId: "n1", title: "T", description: "Build it.", visualRefs: [VisualRef(visualID: "pairing")], archRefs: ["a.mts"])
        let execution = #"{"flight_deck":{"execution":{"v":1,"kind":"code"}}}"#
        _ = await BeadWriter(runner: r, actor: "a", planSlug: "my-plan").apply([.create(bead)], project: "/p", agentContexts: ["n1": execution])
        XCTAssertTrue((descriptionArg(r) ?? "").contains("Fidelity references"))
        let context = try XCTUnwrap(contextArg(r))
        XCTAssertEqual(ArchReferences.refs(inAgentContext: context), ["a.mts"])
        let root = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(context.utf8)) as? [String: Any])
        XCTAssertEqual(((root["flight_deck"] as? [String: Any])?["execution"] as? [String: Any])?["kind"] as? String, "code")
    }

    func testNoArchRefsWritesNoAgentContext() async {
        let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
        _ = await BeadWriter(runner: r, actor: "a", planSlug: nil)
            .apply([.create(NewBead(tempId: "n1", title: "T", description: "Build it.", archRefs: []))], project: "/p")
        XCTAssertNil(contextArg(r))
    }

    func testNoRefsOrNoSlugLeavesTheDescriptionAlone() async {
        for (slug, refs) in [(String?.none, [VisualRef(visualID: "a")]), ("s", nil), ("s", [])] as [(String?, [VisualRef]?)] {
            let r = RecordingRunner(replies: ["br create": (#"{"id":"b9"}"#, 0), "br sync": ("", 0)])
            _ = await BeadWriter(runner: r, actor: "a", planSlug: slug)
                .apply([.create(NewBead(tempId: "n1", title: "T", description: "Build it.", visualRefs: refs))], project: "/p")
            XCTAssertEqual(descriptionArg(r), "Build it.")
        }
    }
}
