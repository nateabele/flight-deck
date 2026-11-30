import Foundation

/// What a person has to provide before a task can run.
public enum NeedKind: String, Codable, Sendable, CaseIterable {
    case credential, infra, access, approval, outbound, signoff

    /// Whether a probe can tell the need is met. An approval, an outbound message and a
    /// sign-off are a person's word, not a state of the machine.
    public var takesProbe: Bool {
        switch self {
        case .credential, .infra, .access: true
        case .approval, .outbound, .signoff: false
        }
    }
}

/// How the need came to be on the plan.
public enum NeedSource: String, Codable, Sendable { case declared, inferred, blocked }

/// A check that runs only on the maintainer's click.
public enum NeedProbe: Codable, Equatable, Sendable {
    /// Met when the environment variable is set and non-empty. The value is never read back.
    case env(String)
    /// Met when the command exits 0.
    case command(String, timeoutSeconds: Int)

    public static let timeoutRange = 1...120
    public static let defaultTimeoutSeconds = 30

    private enum CodingKeys: String, CodingKey {
        case env, command
        case timeoutSeconds = "timeout_s"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        if let name = try c.decodeIfPresent(String.self, forKey: .env) {
            self = .env(name)
        } else if let command = try c.decodeIfPresent(String.self, forKey: .command) {
            let seconds = try c.decodeIfPresent(Int.self, forKey: .timeoutSeconds) ?? Self.defaultTimeoutSeconds
            self = .command(command, timeoutSeconds: min(max(seconds, Self.timeoutRange.lowerBound), Self.timeoutRange.upperBound))
        } else {
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "A probe needs env or command"))
        }
    }

    /// Reads an optional probe the way a strict-mode model writes it: an object whose `env` and
    /// `command` are both null means "no probe", not a malformed one.
    fileprivate static func decodeIfPresent<K: CodingKey>(from container: KeyedDecodingContainer<K>, forKey key: K) throws -> NeedProbe? {
        guard container.contains(key), try !container.decodeNil(forKey: key) else { return nil }
        let shape = try container.nestedContainer(keyedBy: CodingKeys.self, forKey: key)
        let named = try shape.decodeIfPresent(String.self, forKey: .env) != nil
            || shape.decodeIfPresent(String.self, forKey: .command) != nil
        return named ? try container.decode(NeedProbe.self, forKey: key) : nil
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .env(let name):
            try c.encode(name, forKey: .env)
        case .command(let command, let seconds):
            try c.encode(command, forKey: .command)
            try c.encode(seconds, forKey: .timeoutSeconds)
        }
    }
}

public struct NeedAlternative: Codable, Equatable, Sendable {
    public var label: String
    public var probe: NeedProbe?
    public init(label: String, probe: NeedProbe? = nil) { self.label = label; self.probe = probe }

    private enum CodingKeys: String, CodingKey { case label, probe }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        label = try c.decode(String.self, forKey: .label)
        probe = try NeedProbe.decodeIfPresent(from: c, forKey: .probe)
    }
}

/// A need the maintainer marked met without a passing probe.
public struct NeedResolution: Codable, Equatable, Sendable {
    public var reason: String
    public var at: Date
    public init(reason: String, at: Date) { self.reason = reason; self.at = at }
}

public struct Need: Codable, Equatable, Sendable {
    public var kind: NeedKind
    public var source: NeedSource
    /// Why the need exists. Required for `inferred` and `blocked`.
    public var evidence: String?
    public var probe: NeedProbe?
    /// Met when any one alternative passes.
    public var anyOf: [NeedAlternative]?
    /// Set by Mark met before the need bead is released.
    public var met: NeedResolution?

    public init(kind: NeedKind, source: NeedSource, evidence: String? = nil, probe: NeedProbe? = nil,
                anyOf: [NeedAlternative]? = nil, met: NeedResolution? = nil) {
        self.kind = kind; self.source = source; self.evidence = evidence
        self.probe = kind.takesProbe ? probe : nil
        self.anyOf = kind.takesProbe ? anyOf : anyOf?.map { NeedAlternative(label: $0.label) }
        self.met = met
    }

    public var labels: [String] { ["need", "need:\(kind.rawValue)"] }

    /// What Mark met and Check again run: the need's own probe, else every `any_of`
    /// alternative's. Empty when a click alone settles it — no probe at all, or an `any_of`
    /// alternative without one, which the person's word meets.
    public var probesToRun: [NeedProbe] {
        if let probe { return [probe] }
        guard let anyOf, !anyOf.isEmpty else { return [] }
        let probes = anyOf.compactMap(\.probe)
        return probes.count == anyOf.count ? probes : []
    }

    private enum CodingKeys: String, CodingKey {
        case kind, source, evidence, probe, met
        case anyOf = "any_of"
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(kind: try c.decode(NeedKind.self, forKey: .kind),
                  source: try c.decode(NeedSource.self, forKey: .source),
                  evidence: try c.decodeIfPresent(String.self, forKey: .evidence),
                  probe: try NeedProbe.decodeIfPresent(from: c, forKey: .probe),
                  anyOf: try c.decodeIfPresent([NeedAlternative].self, forKey: .anyOf),
                  met: try c.decodeIfPresent(NeedResolution.self, forKey: .met))
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: CodingKeys.self)
        try c.encode(kind, forKey: .kind)
        try c.encode(source, forKey: .source)
        try c.encodeIfPresent(evidence, forKey: .evidence)
        try c.encodeIfPresent(probe, forKey: .probe)
        try c.encodeIfPresent(anyOf, forKey: .anyOf)
        try c.encodeIfPresent(met, forKey: .met)
    }
}
