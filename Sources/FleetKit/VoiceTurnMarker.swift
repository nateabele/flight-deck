import Foundation

/// A one-shot note that the next matching hook event on one tab belongs to a voice turn.
///
/// The phone sends a voice prompt or answer through the Mac, which writes one of these before
/// it types the text. A Claude hook then reads it, prints the voice conditioning as context,
/// and deletes it. Foundation only: this file also compiles into the iOS target.
public struct VoiceTurnMarker: Codable, Equatable, Sendable {
    public enum Event: String, Codable, Sendable {
        case userPromptSubmit = "UserPromptSubmit"
        case postToolUse = "PostToolUse"
    }

    public var event: Event
    /// The tool call the marker waits for. Required when `event` is `.postToolUse`; nil otherwise.
    public var toolUseID: String?
    /// The phone's idempotency token. A repeated write with the same token is the same marker.
    public var token: UUID
    public var writtenAt: Date

    public init(event: Event, toolUseID: String? = nil, token: UUID, writtenAt: Date) {
        self.event = event
        self.toolUseID = toolUseID
        self.token = token
        self.writtenAt = writtenAt
    }
}

/// The on-disk form of `VoiceTurnMarker`: one JSON file per tab under the event directory.
///
/// The file name is the tab's UUID in uppercase, which is how `FLIGHT_DECK_SESSION_ID` is
/// spelled. Matching on the tab parses the string as a UUID, so a lowercase spelling finds
/// the same file.
public enum VoiceTurnMarkers {
    /// How long a `UserPromptSubmit` marker is good for. Its hook fires within seconds of the
    /// typing, or never: claude can take the text into a running turn without one. Past this the
    /// prompt being submitted is somebody else's, typed at the desk.
    public static let promptLife: TimeInterval = 60

    /// `<eventDir>/voice-turns/<TAB-UUID-uppercase>.json`
    public static func url(tab: UUID, eventDirectory: URL) -> URL {
        eventDirectory
            .appendingPathComponent("voice-turns", isDirectory: true)
            .appendingPathComponent("\(tab.uuidString).json")
    }

    /// Atomic write; overwrites (idempotent per token). Returns false on any failure.
    @discardableResult
    public static func write(_ m: VoiceTurnMarker, tab: UUID, eventDirectory: URL) -> Bool {
        let file = url(tab: tab, eventDirectory: eventDirectory)
        do {
            try FileManager.default.createDirectory(
                at: file.deletingLastPathComponent(), withIntermediateDirectories: true
            )
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try encoder.encode(m).write(to: file, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    /// Hook side. Returns true when the voice context should be printed for this event.
    ///
    /// - A marker that matches the event (and `toolUseID` for `PostToolUse`) is deleted and
    ///   the result is true. A `UserPromptSubmit` marker is consumed by the first prompt, so a
    ///   second prompt gets nothing. One older than `promptLife` is deleted and the result is
    ///   false. A `PostToolUse` marker has no age limit: a tool call can run for minutes.
    /// - `Stop` deletes any marker and returns false. A marker still present at the end of a
    ///   turn was not used by that turn, so it must not condition a later one.
    /// - `UserPromptSubmit` against a `PostToolUse` marker deletes it and returns false. That
    ///   marker is stale: the user has moved on without its tool call firing.
    /// - Anything else keeps the marker and returns false.
    ///
    /// Never throws. A marker that cannot be decoded is left alone, because its event is
    /// unknown, and the `Stop` rule still deletes it.
    public static func consume(
        hookEvent: String, toolUseID: String?, tab: String, eventDirectory: URL, now: Date = Date()
    ) -> Bool {
        guard let tabID = UUID(uuidString: tab) else { return false }
        let file = url(tab: tabID, eventDirectory: eventDirectory)

        if hookEvent == "Stop" {
            try? FileManager.default.removeItem(at: file)
            return false
        }

        guard let data = try? Data(contentsOf: file) else { return false }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard let marker = try? decoder.decode(VoiceTurnMarker.self, from: data) else { return false }

        switch hookEvent {
        case "UserPromptSubmit":
            try? FileManager.default.removeItem(at: file)
            return marker.event == .userPromptSubmit
                && now.timeIntervalSince(marker.writtenAt) <= promptLife
        case "PostToolUse":
            guard marker.event == .postToolUse, let toolUseID, marker.toolUseID == toolUseID else {
                return false
            }
            try? FileManager.default.removeItem(at: file)
            return true
        default:
            return false
        }
    }
}
