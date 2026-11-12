import Foundation

/// Where a written task keeps the `fd-arch` entry keys it implements (`NewBead.archRefs`): its
/// `br` `agent_context` JSON, at `flight_deck.architecture` = `{"v": 1, "refs": [...]}`, beside
/// the execution block (`ExecutionBlockCodec`, `flight_deck.execution`). `br` has no field of its
/// own for them, and the description is text people read, so they stay out of it. `br show` and a
/// claim print `agent_context` to the agent working the task, which then sees what it implements.
///
/// Writing merges: every other key, the execution block's included, is kept, and the codec's own
/// writes keep this one. The inspector does not read this: it reads `TaskSet.Node.archRefs`, from
/// the change set.
public enum ArchReferences {
    static let key = "architecture"
    static let version = 1

    /// `agentContext` with `refs` written in; `agentContext` unchanged when there is nothing to
    /// cite (nil stays nil). Throws `ExecutionBlockError.notJSONObject` (or `.invalidField` for a
    /// `flight_deck` that is not an object) rather than overwrite a context another tool owns.
    public static func encode(_ refs: [String]?, into agentContext: String?) throws -> String? {
        guard let refs, !refs.isEmpty else { return agentContext }
        var root: [String: Any] = [:]
        if let text = agentContext, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            guard let obj = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) as? [String: Any] else {
                throw ExecutionBlockError.notJSONObject
            }
            root = obj
        }
        if let raw = root["flight_deck"], !(raw is NSNull), raw as? [String: Any] == nil {
            throw ExecutionBlockError.invalidField("flight_deck", "not an object")
        }
        var fd = root["flight_deck"] as? [String: Any] ?? [:]
        fd[key] = ["v": version, "refs": refs] as [String: Any]
        root["flight_deck"] = fd
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    /// The keys `encode` wrote; empty for no context, one that is not JSON, or one without them.
    /// Entries that are not strings are skipped.
    public static func refs(inAgentContext agentContext: String?) -> [String] {
        guard let text = agentContext,
              let root = (try? JSONSerialization.jsonObject(with: Data(text.utf8), options: [.fragmentsAllowed])) as? [String: Any],
              let fd = root["flight_deck"] as? [String: Any],
              let arch = fd[key] as? [String: Any],
              let refs = arch["refs"] as? [Any] else { return [] }
        return refs.compactMap { $0 as? String }
    }
}
