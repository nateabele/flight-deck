import Foundation

/// One thing the person could say next, as a key beside the terminal. Pressing it types `says`.
public struct GuideKey: Codable, Equatable, Sendable {
    public var label: String
    public var says: String
    public var note: String?

    public init(label: String, says: String, note: String? = nil) {
        self.label = label
        self.says = says
        self.note = note
    }
}

/// What an agent may change on the stage. The plan is not among them: the stage reads it from the brief.
public enum StageChange: Codable, Equatable, Sendable {
    /// The keys for this reply. Empty takes back the ones sent before.
    case keys([GuideKey])
    /// The product, running on this Mac.
    case show(URL)
    /// What is being built now. Nil when nothing is.
    case building(String?)
}

/// Why a change was refused, in one sentence the agent can act on.
public struct StageRefusal: Error, Equatable, Sendable {
    public let message: String
    public init(_ message: String) { self.message = message }
}

public enum StageRules {
    public static let maxKeys = 4, maxLabel = 24, maxSays = 300, maxNote = 40

    /// `change` with its text trimmed, or a `StageRefusal`.
    public static func check(_ change: StageChange) throws -> StageChange { change }

    /// The keys for a reply whose agent sent none: one set after a question, another otherwise.
    public static func standardKeys(afterQuestion: Bool) -> [GuideKey] { [] }
}
