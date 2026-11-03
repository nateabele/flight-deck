import FleetKit
import XCTest

final class WireConversationWireTests: XCTestCase {
    /// A newer phone against an older Mac must degrade to today's behaviour rather than
    /// failing the whole catalogue — `WireConversationCatalogue` decodes its `conversations`
    /// array in one shot, so one old-shaped element would otherwise lose every conversation
    /// in the reply.
    func testDecodesPayloadMissingTheAgentKey() throws {
        let legacy = """
            {"id":"abc","name":"old chat","projectPath":"/w/fd"}
            """
        let conversation = try JSONDecoder().decode(
            WireConversation.self, from: Data(legacy.utf8)
        )
        XCTAssertEqual(conversation.agent, "claude")
        XCTAssertEqual(conversation.id, "abc")
    }

    /// A codex conversation must round-trip as codex, not silently degrade to the "claude"
    /// default — that default exists for version skew, not to overwrite a value that was
    /// actually sent.
    func testCodexAgentRoundTrips() throws {
        let conversation = WireConversation(
            id: "abc", name: "old chat", projectPath: "/w/fd", agent: "codex"
        )
        let round = try JSONDecoder().decode(
            WireConversation.self, from: JSONEncoder().encode(conversation)
        )
        XCTAssertEqual(round.agent, "codex")
    }

    /// A Mac that predates cloud sessions sends none of the new keys: the entry decodes as
    /// a local conversation rather than failing the catalogue.
    func testWireConversationDecodesOldJSON() throws {
        let legacy = """
            {"id":"abc","name":"old chat","projectPath":"/w/fd","agent":"codex"}
            """
        let conversation = try JSONDecoder().decode(
            WireConversation.self, from: Data(legacy.utf8)
        )
        XCTAssertEqual(conversation, WireConversation(
            id: "abc", name: "old chat", projectPath: "/w/fd", agent: "codex"
        ))
    }

    func testWireConversationRoundTripsCloudFields() throws {
        let conversation = WireConversation(
            id: "cse_1", name: "cloud work", projectPath: "", origin: .cloud,
            repo: "owner/repo", branch: "feature", cloudState: "running",
            updatedAt: Date(timeIntervalSince1970: 1_800_000_000)
        )
        let round = try JSONDecoder().decode(
            WireConversation.self, from: JSONEncoder().encode(conversation)
        )
        XCTAssertEqual(round, conversation)
    }

    /// A local entry encodes exactly the keys it always did, so an old phone sees the bytes
    /// it always saw.
    func testALocalConversationEncodesNoCloudKeys() throws {
        let data = try JSONEncoder().encode(
            WireConversation(id: "abc", name: "n", projectPath: "/w/fd")
        )
        let keys = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any]).keys
        XCTAssertEqual(Set(keys), ["id", "name", "projectPath", "agent"])
    }

    /// An origin a later Mac invents degrades to local rather than throwing away the
    /// whole catalogue.
    func testAnUnknownOriginDecodesAsNil() throws {
        let future = """
            {"id":"abc","name":"n","projectPath":"","origin":"somewhere"}
            """
        let conversation = try JSONDecoder().decode(
            WireConversation.self, from: Data(future.utf8)
        )
        XCTAssertNil(conversation.origin)
    }

    /// A catalogue from a Mac that predates `sessionConversations` must still decode — the
    /// phone then falls back to claiming each tab by its own id, which is what it did before.
    func testACatalogueMissingSessionConversationsDecodesAsEmpty() throws {
        let legacy = """
            {"conversations":[],"sessionActivity":{}}
            """
        let catalogue = try JSONDecoder().decode(
            WireConversationCatalogue.self, from: Data(legacy.utf8)
        )
        XCTAssertEqual(catalogue.sessionConversations, [:])
    }

    func testSessionConversationsRoundTrip() throws {
        let tab = UUID().uuidString
        let catalogue = WireConversationCatalogue(
            conversations: [], sessionActivity: [:], sessionConversations: [tab: "thread-1"]
        )
        let round = try JSONDecoder().decode(
            WireConversationCatalogue.self, from: JSONEncoder().encode(catalogue)
        )
        XCTAssertEqual(round.sessionConversations, [tab: "thread-1"])
    }
}
