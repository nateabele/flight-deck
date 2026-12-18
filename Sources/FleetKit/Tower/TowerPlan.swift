import Foundation

public enum TowerPlanError: Error, Equatable { case malformed(String) }

/// What the model returns. Session handles (`s1`...) are resolved by the gate, never trusted here.
public struct TowerPlan: Decodable, Equatable, Sendable {
    public var actions: [TowerAction]
    public var question: String?
    public var say: String?

    public init(actions: [TowerAction], question: String? = nil, say: String? = nil) {
        self.actions = actions
        self.question = question
        self.say = say
    }

    private enum Keys: String, CodingKey { case actions, question, say }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        // A missing `actions` is "none": a model that only wants to talk has nothing to list.
        actions = try c.decodeIfPresent([TowerAction].self, forKey: .actions) ?? []
        question = try c.decodeIfPresent(String.self, forKey: .question)
        say = try c.decodeIfPresent(String.self, forKey: .say)
    }

    /// Decodes the model's JSON. A reply that does nothing and says nothing is malformed: it
    /// would otherwise reach the person as silence, which reads as a hang.
    public static func decode(_ data: Data) throws(TowerPlanError) -> TowerPlan {
        let plan: TowerPlan
        do {
            plan = try JSONDecoder().decode(TowerPlan.self, from: data)
        } catch {
            throw .malformed("\(error)")
        }
        let hasWords = [plan.question, plan.say].contains { !($0 ?? "").isEmpty }
        if plan.actions.isEmpty && !hasWords { throw .malformed("no actions, question or say") }
        return plan
    }
}

public enum TowerAction: Equatable, Sendable {
    case prompt(session: String, text: String, mode: TowerPromptMode)
    case answer(session: String, option: Int?, label: String?, text: String?)
    case allow(session: String)
    case deny(session: String)
    case approvePlan(session: String, feedback: String?)
    case sendBackPlan(session: String, feedback: String)
    case interrupt(session: String)
    case select(session: String)
    case close(session: String)
    case open(project: String?, agent: String?, name: String?, prompt: String?)
    case investigate(sessions: [String], question: String)
    case repeatLast
}

extension TowerAction: Decodable {
    private enum Keys: String, CodingKey {
        case kind, session, text, mode, option, label, feedback, project, agent, name, prompt, sessions, question
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        let kind = try c.decode(String.self, forKey: .kind)
        func session() throws -> String { try c.decode(String.self, forKey: .session) }
        switch kind {
        case "prompt":
            // No mode means the plain case; an unrecognised one is an error, not a silent "now".
            let mode = try c.decodeIfPresent(TowerPromptMode.self, forKey: .mode) ?? .now
            self = .prompt(session: try session(), text: try c.decode(String.self, forKey: .text), mode: mode)
        case "answer":
            self = .answer(session: try session(), option: try c.decodeIfPresent(Int.self, forKey: .option),
                           label: try c.decodeIfPresent(String.self, forKey: .label),
                           text: try c.decodeIfPresent(String.self, forKey: .text))
        case "allow": self = .allow(session: try session())
        case "deny": self = .deny(session: try session())
        case "approvePlan":
            self = .approvePlan(session: try session(), feedback: try c.decodeIfPresent(String.self, forKey: .feedback))
        case "sendBackPlan":
            self = .sendBackPlan(session: try session(), feedback: try c.decode(String.self, forKey: .feedback))
        case "interrupt": self = .interrupt(session: try session())
        case "select": self = .select(session: try session())
        case "close": self = .close(session: try session())
        case "open":
            self = .open(project: try c.decodeIfPresent(String.self, forKey: .project),
                         agent: try c.decodeIfPresent(String.self, forKey: .agent),
                         name: try c.decodeIfPresent(String.self, forKey: .name),
                         prompt: try c.decodeIfPresent(String.self, forKey: .prompt))
        case "investigate":
            self = .investigate(sessions: try c.decode([String].self, forKey: .sessions),
                                question: try c.decode(String.self, forKey: .question))
        case "repeatLast": self = .repeatLast
        default:
            throw DecodingError.dataCorruptedError(forKey: .kind, in: c, debugDescription: "unknown kind \(kind)")
        }
    }
}

extension TowerPlan {
    /// The model's output contract, for `claude --json-schema` and OpenAI `response_format`.
    /// Flat on purpose: strict-mode structured outputs reject `oneOf` over differently shaped
    /// objects, and a per-kind schema would fail on the models that cannot express it.
    public static let jsonSchema: String = """
    {
      "type": "object",
      "properties": {
        "actions": {
          "type": "array",
          "items": {
            "type": "object",
            "properties": {
              "kind": {
                "type": "string",
                "enum": ["prompt", "answer", "allow", "deny", "approvePlan", "sendBackPlan",
                         "interrupt", "select", "close", "open", "investigate", "repeatLast"]
              },
              "session": {"type": "string", "description": "A session handle such as s1."},
              "text": {"type": "string"},
              "mode": {"type": "string", "enum": ["now", "redirect", "wait"]},
              "option": {"type": "integer"},
              "label": {"type": "string"},
              "feedback": {"type": "string"},
              "project": {"type": "string"},
              "agent": {"type": "string"},
              "name": {"type": "string"},
              "prompt": {"type": "string"},
              "sessions": {"type": "array", "items": {"type": "string"}},
              "question": {"type": "string"}
            },
            "required": ["kind"]
          }
        },
        "question": {"type": "string", "description": "Ask this instead of guessing."},
        "say": {"type": "string", "description": "A short spoken reply."}
      }
    }
    """
}
