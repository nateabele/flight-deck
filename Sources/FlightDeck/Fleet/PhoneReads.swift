import FleetKit
import Foundation
import IntakeKit

/// What `file.read` and `timeline.page` need to know about each tab, readable off main.
///
/// **It cannot lag the store.** `SessionStore` replaces it synchronously, inside the `didSet`
/// of each thing the answers derive from (`publishPhoneReadFacts`), so there is no moment a
/// later main-actor turn sees one value and this another. The fleet events that tell a phone
/// something changed are recorded after those `didSet`s, so a phone never hears of a change
/// and then reads from before it. A change still waiting in the main queue (a `/clear` the
/// status watcher has seen and not yet applied) is missing from both.
///
/// A lock rather than a queue: the writer is the main actor and must not wait behind a reader.
final class PhoneReadFacts: @unchecked Sendable {
    struct Tab: Sendable {
        let agent: AgentID
        let transcript: Transcript
        /// Who says where a subagent's file is (`AgentID.openPromptReader`, main-actor to ask).
        let subagents: AgentOpenPromptReader?
        /// `SessionStore.fileBases(of:)`.
        let bases: [String]

        var source: TimelineSource {
            switch transcript {
            case .file(let url):
                return .file(agent: agent, url: url)
            case .grok(let home, let workingDirectory, let conversation):
                return .file(agent: agent, url: GrokSessionFiles.transcriptURL(
                    home: home, workingDirectory: workingDirectory, conversationID: conversation))
            case .none:
                return .noTranscript
            }
        }
    }

    enum Transcript: Sendable {
        case file(URL)
        /// Resolved by the reader: grok's path is found by listing directories that appear
        /// without any change to the store, so a URL computed at publish time could be wrong
        /// for good, and listing them on main is the cost this exists to avoid.
        case grok(home: URL, workingDirectory: String, conversation: UUID)
        case none
    }

    private let lock = NSLock()
    private var tabs: [UUID: Tab] = [:]

    func replace(_ tabs: [UUID: Tab]) {
        lock.withLock { self.tabs = tabs }
    }

    func tab(_ id: UUID) -> Tab? {
        lock.withLock { tabs[id] }
    }
}

/// Answers a paired phone's reads from `PhoneReadFacts`, off the main queue, which under load
/// took 3-15 s to reach (2026-12-23) while a person watched a spinner.
///
/// **Only ever a success.** A missing tab or any refusal answers nil and `FleetService` asks
/// the main actor as it always did, so no refusal a phone sees comes from a copy.
struct PhoneReads: @unchecked Sendable {
    let facts: PhoneReadFacts
    let reader: TimelineService.Reader

    static func serves(_ request: FleetRequest) -> Bool {
        switch request {
        case .fileRead, .timeline: true
        default: false
        }
    }

    /// Blocking I/O: never call it on main or on `FleetService.socketQueue`.
    func answer(_ request: FleetRequest, cid: Int) -> ServerFrame? {
        switch request {
        case .fileRead(let session, let path, let offset, let limit, let maxPixel):
            guard let tab = facts.tab(session),
                  case .success(let chunk) = FileReadService.read(
                      bases: tab.bases, path: path, offset: offset, limit: limit, maxPixel: maxPixel)
            else { return nil }
            return .fileChunk(cid: cid, chunk)
        case .timeline(let session, let anchor, let limit, let agent):
            guard let tab = facts.tab(session),
                  case .success(let page) = TimelineService.read(
                      source: tab.source, subagents: tab.subagents, session: session, agent: agent,
                      anchor: anchor, limit: limit, reader: reader)
            else { return nil }
            return .page(cid: cid, page)
        default:
            return nil
        }
    }
}
