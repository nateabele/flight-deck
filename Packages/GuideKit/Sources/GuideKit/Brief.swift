import CryptoKit
import Foundation

public struct BriefConfirmation: Codable, Equatable, Sendable {
    public let digest: String
    public let confirmedAt: Date
    public let via: String  // "plan-approval" | "card" | "stage"
    /// The brief as it was approved, for showing what changed since and for putting it back. Nil in a
    /// confirmation from before it was kept. Read it through `approvedText`.
    public let text: String?

    public init(digest: String, confirmedAt: Date, via: String, text: String? = nil) {
        self.digest = digest
        self.confirmedAt = confirmedAt
        self.via = via
        self.text = text
    }

    /// `text`, if it is what the digest was taken of. An agent can write this file, and any other text
    /// put back as the old plan would be confirmed without the person having seen it.
    public var approvedText: String? { text.flatMap { Brief.digest(of: Data($0.utf8)) == digest ? $0 : nil } }
}

public enum BriefState: Equatable, Sendable {
    case absent
    case draft(digest: String)
    case confirmed(BriefConfirmation)
    /// Confirmed once, then edited: an amendment awaiting a fresh confirmation.
    case stale(BriefConfirmation, currentDigest: String)

    public var isConfirmed: Bool {
        if case .confirmed = self { return true }
        return false
    }

    public var label: String {
        switch self {
        case .absent: "absent"
        case .draft: "draft"
        case .confirmed: "confirmed"
        case .stale: "stale"
        }
    }
}

public enum BriefError: Error, Equatable {
    case noBrief
    /// The brief is no longer the text the person was shown.
    case changed
    /// The approved text was not kept, or is not the one that was approved.
    case noApprovedText
}

public enum Brief {
    /// Lowercase hex SHA-256. Byte-exact on purpose: a whitespace-only edit still invalidates a
    /// confirmation, so the user never confirms text that differs from what is on disk.
    public static func digest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    public static func state(in project: GuideProject) -> BriefState {
        guard let data = try? Data(contentsOf: project.briefURL) else { return .absent }
        let current = digest(of: data)
        // An unreadable confirmation file must not close the gate: treat it as never confirmed.
        guard let raw = try? Data(contentsOf: project.confirmationURL),
              let confirmation = try? decoder.decode(BriefConfirmation.self, from: raw)
        else { return .draft(digest: current) }
        return confirmation.digest == current
            ? .confirmed(confirmation)
            : .stale(confirmation, currentDigest: current)
    }

    /// Writes the plan, whole or not at all. The same text again is left alone.
    public static func write(_ markdown: String, in project: GuideProject) throws {
        let data = Data(markdown.utf8)
        guard (try? Data(contentsOf: project.briefURL)) != data else { return }
        try FileManager.default.createDirectory(at: project.guideDirectory, withIntermediateDirectories: true)
        try data.write(to: project.briefURL, options: .atomic)
    }

    /// `shown`, when given, is the digest of the text the person agreed to; any other brief is refused
    /// and nothing is written. Compared here, against the one read that is then confirmed, because a
    /// check made by the caller could pass just before the file changes.
    @discardableResult
    public static func confirm(in project: GuideProject, via: String, now: Date,
                               expecting shown: String? = nil) throws -> BriefConfirmation {
        guard let data = try? Data(contentsOf: project.briefURL) else { throw BriefError.noBrief }
        if let shown, shown != digest(of: data) { throw BriefError.changed }
        // The file stores whole seconds (ISO-8601), so truncate here: otherwise the value returned
        // differs from the one `state` reads back for any real Date().
        let whole = Date(timeIntervalSince1970: now.timeIntervalSince1970.rounded(.down))
        let confirmation = BriefConfirmation(digest: digest(of: data), confirmedAt: whole, via: via,
                                             text: String(data: data, encoding: .utf8))
        try encoder.encode(confirmation).write(to: project.confirmationURL, options: .atomic)
        return confirmation
    }

    /// Puts the approved text back over `shown`, the digest of the change the person turned down. The
    /// brief is then confirmed again, for its bytes are the approved ones. Writes nothing over any other text.
    public static func keepConfirmed(in project: GuideProject, over shown: String) throws {
        guard case .stale(let confirmation, let current) = state(in: project) else { throw BriefError.changed }
        guard let text = confirmation.approvedText else { throw BriefError.noApprovedText }
        guard current == shown else { throw BriefError.changed }
        try Data(text.utf8).write(to: project.briefURL, options: .atomic)
    }

    private static var encoder: JSONEncoder {
        let e = JSONEncoder()
        e.dateEncodingStrategy = .iso8601
        e.outputFormatting = [.prettyPrinted, .sortedKeys]
        return e
    }

    private static var decoder: JSONDecoder {
        let d = JSONDecoder()
        d.dateDecodingStrategy = .iso8601
        return d
    }
}
