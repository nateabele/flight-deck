import FleetKit
import XCTest

/// Which fences both apps draw as diagram cards, and what a card's header says. The two diagrams
/// are the Quarry History H2a plan's own (intake 2F3E8975, checkpoint 2).
final class PlanDiagramTests: XCTestCase {
    static let state = """
    stateDiagram-v2
        state "Unchanged (prior state kept)" as Unchanged
        [*] --> Live: eligible edit or AI turn
        Live --> Checking: undo
        Redoable --> Checking: redo
        Checking --> Blocked: dependency, unreadable basis, or missing snapshot
        Blocked --> Checking: refreshed state permits retry
        Checking --> Held: checked Batch held; no move
        Held --> Checking: accepted; revalidate same target
        Held --> Unchanged: cancelled or refused
        Checking --> Unchanged: stale target, demotion, or conflict
        Checking --> Redoable: undo appended; original dots hollow
        Checking --> Live: redo appended; original dots live
        Redoable --> Redoable: independent peer edit
        Redoable --> ArchivedLane: own new edit clears redo; hollow dots remain
        note right of Checking
            One enabled press is one step. The third in one direction opens the drawer.
        end note
    """

    static let sequence = """
    sequenceDiagram
        participant D as Designer
        participant C as Workspace channel
        participant O as Owner and per-member guard
        D->>C: undo or redo with patchId and expectedTarget
        C->>O: check history role; on_owner
        O->>O: validate retry identity or reserve target at seen
        alt matching move already committed
            O-->>C: original committed result
        end
        C-->>D: re-read role; filtered reply
        Note over C,D: Reply and broadcast may arrive in either order.
    """

    func testOnlyAMermaidFenceIsADiagram() {
        XCTAssertEqual(PlanDiagram.language(info: "mermaid"), .mermaid)
        XCTAssertEqual(PlanDiagram.language(info: "Mermaid title=x"), .mermaid, "the first word, any case")
        for info in ["", "fd-arch", "fd-visual id=flow", "swift", "mermaidish", "json"] {
            XCTAssertNil(PlanDiagram.language(info: info), info)
        }
    }

    func testTheHeaderNamesTheTypeAndCountsWhatIsInIt() {
        let state = PlanDiagram(language: .mermaid, source: Self.state)
        XCTAssertEqual(state.title, "State diagram")
        XCTAssertEqual(state.tally, "7 states · 13 transitions", "[*] is no state, and a note's lines are not transitions")
        let sequence = PlanDiagram(language: .mermaid, source: Self.sequence)
        XCTAssertEqual(sequence.title, "Sequence diagram")
        XCTAssertEqual(sequence.tally, "3 participants · 5 messages", "a Note is no message")
        let flow = PlanDiagram(language: .mermaid, source: "flowchart TD\n  A[Start] --> B{Is it?}\n  B -->|Yes| C[OK]\n  B -- No --> D\n  C --> D --> E")
        XCTAssertEqual(flow.title, "Flowchart")
        XCTAssertEqual(flow.tally, "5 nodes · 5 links", "a labelled link's label is no node")
    }

    /// Mermaid ends a statement at `;`: a label's semicolons are drawn as the entity, the rest kept.
    func testASemicolonInALabelIsDrawnNotTakenAsANewStatement() {
        let diagram = PlanDiagram(language: .mermaid, source: "sequenceDiagram\n  C->>O: check history role; on_owner\n  A->>B: plain\n  %% a; comment")
        XCTAssertEqual(diagram.drawable, "sequenceDiagram\n  C->>O: check history role#59; on_owner\n  A->>B: plain\n  %% a; comment")
        XCTAssertEqual(diagram.source, "sequenceDiagram\n  C->>O: check history role; on_owner\n  A->>B: plain\n  %% a; comment")
        let plain = PlanDiagram(language: .mermaid, source: "flowchart LR\n  A --> B")
        XCTAssertEqual(plain.drawable, plain.source)
    }

    func testATypeItDoesNotCountStillHasATitleAndAnEmptyFenceIsADiagram() {
        XCTAssertEqual(PlanDiagram(language: .mermaid, source: "%% a comment\n---\ntitle: X\n---\ngantt\n  title Plan").title, "Gantt chart")
        XCTAssertNil(PlanDiagram(language: .mermaid, source: "gantt\n  title Plan").tally)
        XCTAssertEqual(PlanDiagram(language: .mermaid, source: "").title, "Diagram")
        XCTAssertEqual(PlanDiagram(language: .mermaid, source: "notAType\n a").title, "Diagram")
    }
}
