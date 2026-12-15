import CryptoKit
import Foundation

public enum LaneStack: String, Codable, Sendable { case shared, perLane }

/// `<project>/.flightdeck/lanes.json`: how a project runs lanes. It lives in the repo, so a
/// teammate or a merge can change `setup` and `gate`; `LaneReadiness` is what keeps such a
/// change from running unapproved.
public struct LaneSettings: Codable, Equatable, Sendable {
    /// Checkout-relative paths or globs, cloned into each new worktree.
    public var copy: [String]
    /// Run once in a new worktree.
    public var setup: String?
    /// "" = not chosen yet.
    public var gate: String
    /// A regex; group 1 of each matching log line names one failure.
    public var failurePattern: String?
    public var stack: LaneStack
    public var stackName: String?

    public init(copy: [String] = [], setup: String? = nil, gate: String = "", failurePattern: String? = nil,
                stack: LaneStack = .shared, stackName: String? = nil) {
        self.copy = copy; self.setup = setup; self.gate = gate
        self.failurePattern = failurePattern; self.stack = stack; self.stackName = stackName
    }

    private enum CodingKeys: String, CodingKey { case copy, setup, gate, failurePattern, stack, stackName }

    /// Hand-written so a hand-edited file missing a key still loads; the `v` key is ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        copy = try c.decodeIfPresent([String].self, forKey: .copy) ?? []
        setup = try c.decodeIfPresent(String.self, forKey: .setup)
        gate = try c.decodeIfPresent(String.self, forKey: .gate) ?? ""
        failurePattern = try c.decodeIfPresent(String.self, forKey: .failurePattern)
        stack = try c.decodeIfPresent(LaneStack.self, forKey: .stack) ?? .shared
        stackName = try c.decodeIfPresent(String.self, forKey: .stackName)
    }

    /// SHA-256 of `setup` and `gate`: the two strings that run as shell commands. Length
    /// prefixes keep ("ab", "c") apart from ("a", "bc"). `copy` is left out on purpose: it
    /// runs nothing.
    public var commandDigest: String {
        var bytes = Data()
        for part in [setup ?? "", gate] {
            let utf8 = Array(part.utf8)
            bytes.append(contentsOf: Array("\(utf8.count):".utf8))
            bytes.append(contentsOf: utf8)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Why a `copy` entry is refused, or nil. `.beads` and `.git` never travel (a copied
    /// `beads.db` would become a second task store); the rest would escape the checkout.
    /// Compared without case: APFS is case-insensitive, so `.BEADS` is the same folder.
    static func copyProblem(_ entry: String) -> String? {
        if entry.isEmpty { return "an empty copy entry" }
        if entry.hasPrefix("/") { return "copy entry \(entry) is absolute" }
        if entry.contains("..") { return "copy entry \(entry) leaves the checkout" }
        for part in entry.split(separator: "/") where [".beads", ".git"].contains(part.lowercased()) {
            return "copy entry \(entry) names \(part)"
        }
        return nil
    }

    var problem: String? { copy.lazy.compactMap(Self.copyProblem).first }
}

public enum LaneSettingsLoad: Equatable, Sendable {
    case missing
    case loaded(LaneSettings)
    case invalid(String)
}

public struct LaneSettingsUnwritable: Error, Equatable, Sendable {
    public let why: String
}

public struct LaneSettingsStore: Sendable {
    public init() {}

    public static func fileURL(project: URL) -> URL {
        project.appendingPathComponent(".flightdeck", isDirectory: true).appendingPathComponent("lanes.json")
    }

    public func load(project: URL) -> LaneSettingsLoad {
        let url = Self.fileURL(project: project)
        guard FileManager.default.fileExists(atPath: url.path) else { return .missing }
        guard let data = try? Data(contentsOf: url) else { return .invalid("lanes.json could not be read") }
        struct Version: Decodable { let v: Int? }
        if let v = (try? JSONDecoder().decode(Version.self, from: data))?.v, v > 1 {
            return .invalid("written by a newer Flight Deck (v\(v))")
        }
        guard let settings = try? JSONDecoder().decode(LaneSettings.self, from: data) else {
            return .invalid("lanes.json is not valid lane settings")
        }
        if let problem = settings.problem { return .invalid(problem) }
        return .loaded(settings)
    }

    /// Refuses while the current file is invalid: it is the user's to fix, and a save from
    /// Settings' view would destroy it. Also refuses settings `load` would reject.
    public func save(_ s: LaneSettings, project: URL) throws {
        if case .invalid(let why) = load(project: project) { throw LaneSettingsUnwritable(why: why) }
        if let problem = s.problem { throw LaneSettingsUnwritable(why: problem) }
        let url = Self.fileURL(project: project)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        // `v` sits beside the settings' own keys: {"v":1,"copy":…}.
        var object = try JSONSerialization.jsonObject(with: encoder.encode(s)) as? [String: Any] ?? [:]
        object["v"] = 1
        try JSONSerialization.data(withJSONObject: object, options: [.prettyPrinted, .sortedKeys]).write(to: url, options: .atomic)
    }
}

/// Whether a lane may be used. `.ready` is the only case that lets a command from the repo
/// run, and it needs the user's recorded approval of exactly these commands.
public enum LaneReadiness: Equatable, Sendable {
    case ready(LaneSettings)
    case notSetUp
    case needsApproval(LaneSettings)
    case invalid(String)

    /// `approved` is the digest the user approved, kept in their own preferences, not in the repo.
    public static func of(_ load: LaneSettingsLoad, approved: String?) -> LaneReadiness {
        switch load {
        case .missing: return .notSetUp
        case .invalid(let why): return .invalid(why)
        case .loaded(let s):
            if s.gate.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return .notSetUp }
            guard let approved, approved == s.commandDigest else { return .needsApproval(s) }
            return .ready(s)
        }
    }
}
