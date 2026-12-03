import Foundation

/// One line of the phone's live step list: what the agent did, in the words the Mac's own activity
/// row already uses ("Reading PLAN.md"), turned to the past once it moved on ("Read PLAN.md").
public struct ThreadStep: Equatable, Sendable {
    public var label: String
    public var done: Bool
    public init(label: String, done: Bool) { self.label = label; self.done = done }
}

/// A running thread turn's `SeatActivity` as a short step list. Nothing is invented: every step is
/// an action `ActivityParser` recorded from the agent's own stream, and a turn that has done none
/// yet (the agent is still thinking, or the stream has not started) has no steps.
public enum ThreadSteps {
    /// The newest this many are kept; the list is rewritten on every poll, so it must not grow with the run.
    public static let limit = 8
    /// A shell command can be a whole script: cut it for a phone's line.
    static let objectLimit = 48

    public static func project(_ activity: SeatActivity?) -> [ThreadStep] {
        guard let events = activity?.recent else { return [] }
        let actions = events.filter { $0.kind != .think }
        var labels: [String] = []
        for event in actions {
            let label = words(event, past: true)
            // The same thing twice in a row (a re-read after an edit) is one line, not two.
            if label != labels.last { labels.append(label) }
        }
        let shown = Array(labels.suffix(limit))
        guard let current = shown.indices.last else { return [] }
        // The newest action is the one in progress, worded as the row words it.
        let live = words(actions[actions.count - 1], past: false)
        return shown.indices.map { i in
            i == current ? ThreadStep(label: live, done: false) : ThreadStep(label: shown[i], done: true)
        }
    }

    /// "Reading PLAN.md" / "Read PLAN.md"; a search for a pattern reads "Searched for “drawer”".
    static func words(_ event: ActivityEvent, past: Bool) -> String {
        let verb = event.verb ?? fallbackVerb(event.kind)
        let object = event.object
        switch verb {
        case "Reading": return phrase(past ? "Read" : "Reading", object.map(shorten))
        case "Editing": return phrase(past ? "Edited" : "Editing", object.map(shorten))
        case "Searching":
            guard let object else { return past ? "Searched the project" : "Searching the project" }
            return (past ? "Searched for " : "Searching for ") + curly(object)
        case "Searching the web":
            guard let object else { return past ? "Searched the web" : "Searching the web" }
            return (past ? "Searched the web for " : "Searching the web for ") + curly(object)
        case "Listing": return phrase(past ? "Listed" : "Listing", object.map(shorten) ?? "files")
        case "Running": return phrase(past ? "Ran" : "Running", object.map(shorten))
        case "Fetching": return phrase(past ? "Fetched" : "Fetching", object.map(shorten))
        case "Using": return phrase(past ? "Used" : "Using", object.map(shorten))
        default: return phrase(past ? "Did" : "Doing", object.map(shorten))
        }
    }

    /// An event written before verbs were kept: the kind's own verb.
    private static func fallbackVerb(_ kind: ActivityKind) -> String {
        switch kind {
        case .read: "Reading"
        case .edit: "Editing"
        case .search: "Searching"
        case .run: "Running"
        case .think, .other: "Using"
        }
    }

    private static func phrase(_ verb: String, _ object: String?) -> String {
        object.map { verb + " " + $0 } ?? verb
    }

    /// `"pattern"` (the parser quotes a search with straight quotes) as “pattern”.
    private static func curly(_ object: String) -> String {
        var s = object
        if s.hasPrefix("\""), s.hasSuffix("\""), s.count >= 2 { s = String(s.dropFirst().dropLast()) }
        return "“\(shorten(s))”"
    }

    private static func shorten(_ object: String) -> String {
        let line = object.split(whereSeparator: \.isNewline).first.map(String.init) ?? object
        return line.count > objectLimit ? String(line.prefix(objectLimit - 1)) + "…" : line
    }
}
