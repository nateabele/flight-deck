import Foundation

/// One part of the plan, as the stage shows it.
public struct PlanSection: Identifiable, Equatable, Sendable {
    public enum Kind: String, CaseIterable, Sendable {
        case what, who, first, later, cost
        /// Text of the brief that is in none of the five. Shown like the rest, because approving the
        /// plan approves the whole file.
        case other
    }

    public let id: String
    public let kind: Kind
    /// What to call it on the stage: "What it is", and the brief's own heading for `.other`.
    public let title: String
    /// The brief's own words, unrendered. Empty while nobody has said anything about it.
    public let text: String
    public var isEmpty: Bool { text.isEmpty }

    public init(kind: Kind, title: String? = nil, text: String = "", id: String? = nil) {
        self.kind = kind
        self.title = title ?? kind.title
        self.text = text
        self.id = id ?? kind.rawValue
    }
}

extension PlanSection.Kind {
    public var title: String {
        switch self {
        case .what: "What it is"
        case .who: "Who it’s for"
        case .first: "In the first version"
        case .later: "Not yet"
        case .cost: "What it costs"
        case .other: "Also in the plan"
        }
    }
}

/// The direction brief read for the stage.
public struct Plan: Equatable, Sendable {
    /// The product's name, from the brief's first heading. Nil until it has one.
    public var name: String?
    /// Always the five, in order, and then whatever else the brief holds.
    public var sections: [PlanSection]
    /// Whether something is written under each of the five.
    public var isComplete: Bool { sections.allSatisfy { $0.kind == .other || !$0.isEmpty } }

    public init(name: String? = nil, sections: [PlanSection]) {
        self.name = name
        self.sections = sections
    }

    public static let empty = Plan(sections: PlanSection.Kind.allCases.filter { $0 != .other }.map { PlanSection(kind: $0) })

    public init(markdown: String) { self = .empty }
}
