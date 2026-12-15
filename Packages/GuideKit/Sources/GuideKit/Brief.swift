import CryptoKit
import Foundation

public struct BriefConfirmation: Codable, Equatable, Sendable {
    public let digest: String
    public let confirmedAt: Date
    public let via: String  // "plan-approval" | "card"

    public init(digest: String, confirmedAt: Date, via: String) {
        self.digest = digest
        self.confirmedAt = confirmedAt
        self.via = via
    }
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
        let confirmation = BriefConfirmation(digest: digest(of: data), confirmedAt: whole, via: via)
        try encoder.encode(confirmation).write(to: project.confirmationURL, options: .atomic)
        return confirmation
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
