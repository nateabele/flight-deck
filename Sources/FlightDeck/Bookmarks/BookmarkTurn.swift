import Foundation
import IntakeKit

/// What a Claude transcript says about the turn a reply ended, read backwards from the reply.
///
/// The search index cannot answer this. It drops every `isMeta` record, and a message from
/// another agent is one, so in the index an answer to another agent looks like an answer to the
/// person. Other agents' messages outnumbered the person's two to one in 250 real transcripts
/// (2026-12-16), so a rule blind to them would fill the list with notes between agents.
struct BookmarkTurn: Equatable {
    /// The reply ended its turn, rather than being said on the way.
    var isClosing: Bool
    var startedByAgent = false
    /// Files the turn wrote with a file tool, oldest first.
    var written: [String] = []

    /// How far back to look for the turn's start. A turn longer than this is taken as the person's.
    static let maximumLookback = 32 * 1_048_576
    private static let chunk = 262_144

    static func claude(transcript: URL, offset: Int) -> BookmarkTurn? {
        guard let file = try? FileHandle(forReadingFrom: transcript) else { return nil }
        defer { try? file.close() }
        guard let reply = line(at: offset, in: file),
              let record = try? JSONSerialization.jsonObject(with: reply) as? [String: Any] else { return nil }
        var turn = BookmarkTurn(isClosing: (record["message"] as? [String: Any])?["stop_reason"] as? String == "end_turn")
        guard turn.isClosing else { return turn }

        var end = offset
        var partial = Data()
        while end > 0, offset - end < maximumLookback {
            let start = max(0, end - chunk)
            guard (try? file.seek(toOffset: UInt64(start))) != nil,
                  var data = try? file.read(upToCount: end - start) else { break }
            data.append(partial)
            var lines = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: true)
            // The first line of a chunk that does not start the file may be cut; it waits for the next.
            partial = start > 0 && !lines.isEmpty ? Data(lines.removeFirst()) : Data()
            for line in lines.reversed() where turn.take(line) { return turn }
            end = start
        }
        return turn
    }

    /// Folds one earlier record in. True when it is the one that started the turn.
    private mutating func take(_ line: Data) -> Bool {
        if line.range(of: Data(#""tool_use""#.utf8)) != nil, line.range(of: Data(#""file_path""#.utf8)) != nil {
            guard let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let blocks = (record["message"] as? [String: Any])?["content"] as? [[String: Any]] else { return false }
            for block in blocks where ["Write", "Edit", "MultiEdit"].contains(block["name"] as? String) {
                if let path = (block["input"] as? [String: Any])?["file_path"] as? String { written.insert(path, at: 0) }
            }
            return false
        }
        guard line.range(of: Data(#""type":"user""#.utf8)) != nil, line.range(of: Data(#""tool_result""#.utf8)) == nil,
              let record = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              record["type"] as? String == "user" else { return false }
        switch (record["origin"] as? [String: Any])?["kind"] as? String {
        case "peer": startedByAgent = true; return true
        case "human": return begin(record)
        // A finished background task resumes the work somebody asked for earlier: keep looking.
        case .some: return false
        case nil:
            guard record["isMeta"] as? Bool != true, record["isCompactSummary"] as? Bool != true else { return false }
            return begin(record)
        }
    }

    /// The turn began with this prompt, unless it is one Flight Deck types for housekeeping.
    private mutating func begin(_ record: [String: Any]) -> Bool {
        let content = (record["message"] as? [String: Any])?["content"]
        let text = content as? String
            ?? (content as? [[String: Any]])?.first { $0["type"] as? String == "text" }?["text"] as? String ?? ""
        if text.hasPrefix("<command-name>/reload-plugins") || text.hasPrefix("<local-command") { return false }
        startedByAgent = Self.isFromAgent(text)
        return true
    }

    /// A prompt no person wrote: a swarm agent's task, or another agent's message as an agent
    /// other than claude (or an older claude) records it.
    static func isFromAgent(_ prompt: String) -> Bool {
        TaskPrompt.wrote(prompt) || ["<\(PeerMessageEnvelope.tag)", PeerMessageEnvelope.transportNoticeHeader]
            .contains { prompt.hasPrefix($0) }
    }

    private static func line(at offset: Int, in file: FileHandle) -> Data? {
        guard (try? file.seek(toOffset: UInt64(offset))) != nil else { return nil }
        var line = Data()
        while line.count < 8 * 1_048_576, let data = try? file.read(upToCount: chunk), !data.isEmpty {
            if let end = data.firstIndex(of: UInt8(ascii: "\n")) { return line + data[..<end] }
            line.append(data)
        }
        return line.isEmpty ? nil : line
    }
}
