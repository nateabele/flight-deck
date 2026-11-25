import FleetKit
import Foundation

/// Resolves the loose name a person types for a Flight Control intake: its full id, 4+ leading
/// characters of its id, or its exact title. Every Flight Control verb that names an intake
/// goes through here, so they all accept the same spellings and refuse the same way.
public enum CLIIntakeResolver {
    /// `CLISessionResolver`'s floor, for its reason: below it a prefix names several intakes by
    /// accident, so it is refused rather than turned into an ambiguity list.
    private static let minimumPrefixLength = 4

    /// `project` narrows the search to one project's intakes (`intake ls P` and friends); nil
    /// searches every project.
    public static func intake(
        _ token: String, in fleet: FleetSnapshot, project: UUID? = nil
    ) -> Result<UUID, CLIResolveError> {
        let intakes = fleet.projects.filter { project == nil || $0.id == project }.flatMap { $0.intakes ?? [] }

        if let exact = UUID(uuidString: token) {
            // A full id that names no intake is "not found", never a title or prefix search:
            // a full id could otherwise satisfy those by accident.
            return intakes.contains { $0.id == exact } ? .success(exact) : .failure(.notFound(token))
        }

        // Titles before prefixes, as for sessions: an intake titled `cafe` is itself, not the
        // one whose id happens to start with CAFE.
        let titled = intakes.filter { $0.title == token }
        switch titled.count {
        case 1: return .success(titled[0].id)
        case let n where n > 1: return .failure(.ambiguous(token, titled.map(\.id)))
        default: break
        }

        if token.count >= minimumPrefixLength {
            let lowered = token.lowercased()
            let prefixed = intakes.filter { $0.id.uuidString.lowercased().hasPrefix(lowered) }
            switch prefixed.count {
            case 1: return .success(prefixed[0].id)
            case let n where n > 1: return .failure(.ambiguous(token, prefixed.map(\.id)))
            default: break
            }
        }
        return .failure(.notFound(token))
    }

    /// The project an intake is filed under.
    public static func project(of intake: UUID, in fleet: FleetSnapshot) -> WireProject? {
        fleet.projects.first { $0.intakes?.contains { $0.id == intake } == true }
    }
}

/// One thing a person may name inside an intake: a task of its review, an ask thread, a diff.
/// `names` are the exact spellings besides `key` that count (a task's shown id).
struct CLIChoice: Equatable {
    let key: String
    var names: [String] = []
    let title: String
}

/// Why a token did not name exactly one `CLIChoice`.
enum CLIPickError: Error, Equatable {
    case notFound(String)
    case ambiguous(String, [CLIChoice])
}

/// The resolver for the things inside an intake, whose ids are not UUIDs (a task's is
/// `new:ab12` or `fd-7`) or are UUIDs no one types (a thread's). Same order as for intakes: an
/// exact id, then an exact title, then 4+ leading characters of an id.
enum CLIPick {
    private static let minimumPrefixLength = 4

    static func one(_ token: String, among choices: [CLIChoice]) -> Result<CLIChoice, CLIPickError> {
        let lowered = token.lowercased()
        let spellings: (CLIChoice) -> [String] = { ([$0.key] + $0.names).map { $0.lowercased() } }

        let exact = choices.filter { spellings($0).contains(lowered) }
        if exact.count == 1 { return .success(exact[0]) }
        if exact.count > 1 { return .failure(.ambiguous(token, exact)) }

        let titled = choices.filter { $0.title == token }
        if titled.count == 1 { return .success(titled[0]) }
        if titled.count > 1 { return .failure(.ambiguous(token, titled)) }

        if token.count >= minimumPrefixLength {
            let prefixed = choices.filter { spellings($0).contains { $0.hasPrefix(lowered) } }
            if prefixed.count == 1 { return .success(prefixed[0]) }
            if prefixed.count > 1 { return .failure(.ambiguous(token, prefixed)) }
        }
        return .failure(.notFound(token))
    }
}
