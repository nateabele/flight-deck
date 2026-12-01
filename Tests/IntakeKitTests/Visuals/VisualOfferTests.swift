import XCTest
@testable import IntakeKit

/// Triage no longer offers visuals (spec §11 errata, 2026-12-01): they are made without asking. What
/// stays is that what older intakes stored still reads.
final class VisualOfferTests: XCTestCase {
    func testTriageNoLongerAsksWhichVisualsToMake() {
        let prompt = Triage.initialPrompt(intent: "x", graphFile: "/g", triageFile: "/t", agentsFile: nil, readmeFile: nil,
                                          observedAt: Date(timeIntervalSince1970: 0))
        XCTAssertFalse(prompt.contains("visual-offer"), prompt)
        XCTAssertFalse(prompt.contains("which visuals Flight Control should make"), prompt)
    }

    /// An intake saved while triage asked the offer, with the human's ticks, loads, and its question
    /// and answer are just a question and an answer.
    func testAnOldTriageExchangeHoldingTheOfferStillDecodes() throws {
        let offer = StructuredQuestion(id: "visual-offer", text: "Which visuals should Flight Control make?", kind: .multi,
                                       options: [.init(id: "diagram.sequence", label: "Pairing", cost: .init(seconds: 30, tokens: 9000))],
                                       recommended: ["diagram.sequence"], allowOther: true)
        var intake = Intake(projectPath: "/p", intent: "i")
        intake.exchanges = [TriageExchange(questions: [offer.text], answers: ["Pairing"], structured: [offer],
                                           structuredAnswers: [StructuredAnswer(questionID: offer.id, selected: ["diagram.sequence"])])]
        let back = try IntakeJSON.decoder.decode(Intake.self, from: IntakeJSON.encoder.encode(intake))
        XCTAssertEqual(back.exchanges.first?.structured?.first, offer)
        XCTAssertEqual(back.exchanges.first?.structuredAnswers?.first?.selected, ["diagram.sequence"])
    }

    /// An option stored before `cost` decodes, and one with it round-trips.
    func testAnOptionsCostIsOptional() throws {
        let old = try IntakeJSON.decoder.decode(StructuredQuestion.Option.self, from: Data(#"{"id":"a","label":"A"}"#.utf8))
        XCTAssertNil(old.cost)
        let new = StructuredQuestion.Option(id: "a", label: "A", cost: .init(seconds: 1, tokens: 2))
        XCTAssertEqual(try IntakeJSON.decoder.decode(StructuredQuestion.Option.self, from: IntakeJSON.encoder.encode(new)), new)
    }
}
