import XCTest
@testable import IntakeKit

/// Triage's visual offer (spec §11, D11, wave 2): a `multi` question of candidate visuals, each
/// carrying its cost from the manifest, scaled for the model, and the ticked kinds approved for
/// the intake.
final class VisualOfferTests: XCTestCase {
    private let kinds = [
        VisualKindOffer(kind: "diagram.sequence", providerID: "fd.diagram.mermaid", providerName: "Mermaid diagrams",
                        summary: "Message order", output: "mermaid", entry: "diagram.mmd", costSeconds: 20, costTokens: 6000),
        VisualKindOffer(kind: "diagram.state", providerID: "fd.diagram.mermaid", summary: "States", output: "mermaid",
                        entry: "diagram.mmd", costSeconds: 20, costTokens: 6000),
        VisualKindOffer(kind: "comp.screen", providerID: "fd.comp.canvas", summary: "A screen", output: "canvas",
                        entry: "screen.ndjson", costSeconds: 90, costTokens: 30000, unavailable: "comps aren't available yet"),
    ]

    private func offer(_ options: [StructuredQuestion.Option], recommended: [String] = []) -> StructuredQuestion {
        StructuredQuestion(id: VisualOffer.questionID, text: "Which visuals should Flight Control make?", kind: .single,
                           options: options, recommended: recommended, allowOther: false)
    }

    func testTheOfferIsMultiWithOtherAndEachOptionCarriesItsScaledCost() throws {
        let raw = offer([.init(id: "diagram.sequence", label: "Pairing handshake"),
                         .init(id: "diagram.sequence#2", label: "Sync retry", detail: "the retry loop"),
                         .init(id: "comp.screen", label: "Settings screen"),
                         .init(id: "chart.pie", label: "An unknown kind")],
                        recommended: ["diagram.sequence", "comp.screen"])
        let other = StructuredQuestion(id: "q1", text: "Scope?", kind: .text)
        let decorated = VisualOffer.decorate([other, raw], kinds: kinds, model: "claude-opus-4")
        XCTAssertEqual(decorated.first, other, "other questions pass through")
        let q = try XCTUnwrap(decorated.last)
        XCTAssertEqual(q.kind, .multi)
        XCTAssertTrue(q.allowOther)
        XCTAssertEqual(q.options.map(\.id), ["diagram.sequence", "diagram.sequence#2"], "kinds that can't be made are dropped")
        XCTAssertEqual(q.options[0].cost, StructuredQuestion.Cost(seconds: 30, tokens: 9000), "opus thinks longer")
        XCTAssertEqual(q.options[0].detail, "about 30 s, 9000 tokens with claude-opus-4 · Mermaid diagrams")
        XCTAssertEqual(q.options[1].detail, "the retry loop · about 30 s, 9000 tokens with claude-opus-4 · Mermaid diagrams")
        XCTAssertEqual(q.recommended, ["diagram.sequence"])
        XCTAssertEqual(q.cost, StructuredQuestion.Cost(seconds: 60, tokens: 18000))

        let cheap = try XCTUnwrap(VisualOffer.decorate([raw], kinds: kinds, model: "haiku").first)
        XCTAssertEqual(cheap.options[0].cost, StructuredQuestion.Cost(seconds: 12, tokens: 3600))
        XCTAssertTrue(VisualOffer.decorate([offer([.init(id: "comp.screen", label: "x")])], kinds: kinds, model: "m").isEmpty,
                      "an offer with nothing to make is not asked")
    }

    func testTheTickedKindsAreApprovedForTheIntake() {
        var intake = Intake(projectPath: "/p", intent: "i")
        let q = offer([.init(id: "diagram.sequence", label: "a"), .init(id: "diagram.state#2", label: "b"),
                       .init(id: "diagram.flow", label: "c")])
        intake.exchanges = [TriageExchange(questions: [q.text], structured: [q],
                                           structuredAnswers: [StructuredAnswer(questionID: q.id, selected: ["diagram.state#2", "made.up"],
                                                                                other: "a map")])]
        XCTAssertEqual(VisualOffer.approvedKinds(intake), ["diagram.state"], "only the question's own options count")
        XCTAssertEqual(VisualOffer.approvedKinds(Intake(projectPath: "/p", intent: "i")), [])
    }

    func testTriageIsToldWhichKindsItMayOffer() {
        let prompt = Triage.initialPrompt(intent: "x", graphFile: "/g", triageFile: "/t", agentsFile: nil, readmeFile: nil,
                                          observedAt: Date(timeIntervalSince1970: 0), visualKinds: kinds)
        XCTAssertTrue(prompt.contains("add ONE question with id `visual-offer`"), prompt)
        XCTAssertTrue(prompt.contains("  - `diagram.sequence`: Message order"))
        XCTAssertFalse(prompt.contains("comp.screen"), "an unavailable kind is not offered")
        let without = Triage.initialPrompt(intent: "x", graphFile: "/g", triageFile: "/t", agentsFile: nil, readmeFile: nil,
                                           observedAt: Date(timeIntervalSince1970: 0))
        XCTAssertFalse(without.contains("visual-offer"), "no providers, no offer: the prompt is as it was")
    }

    /// An option stored before `cost` decodes, and one with it round-trips.
    func testAnOptionsCostIsOptional() throws {
        let old = try IntakeJSON.decoder.decode(StructuredQuestion.Option.self, from: Data(#"{"id":"a","label":"A"}"#.utf8))
        XCTAssertNil(old.cost)
        let new = StructuredQuestion.Option(id: "a", label: "A", cost: .init(seconds: 1, tokens: 2))
        XCTAssertEqual(try IntakeJSON.decoder.decode(StructuredQuestion.Option.self, from: IntakeJSON.encoder.encode(new)), new)
    }
}
