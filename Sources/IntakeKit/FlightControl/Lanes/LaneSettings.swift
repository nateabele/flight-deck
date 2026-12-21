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
    /// The branch that lanes are cut from and land on. Nil: it is worked out (`LandingGit.mainBranch`).
    public var main: String?

    public init(copy: [String] = [], setup: String? = nil, gate: String = "", failurePattern: String? = nil,
                stack: LaneStack = .shared, stackName: String? = nil, main: String? = nil) {
        self.copy = copy; self.setup = setup; self.gate = gate
        self.failurePattern = failurePattern; self.stack = stack; self.stackName = stackName; self.main = main
    }

    private enum CodingKeys: String, CodingKey { case copy, setup, gate, failurePattern, stack, stackName, main }

    /// Hand-written so a hand-edited file missing a key still loads; the `v` key is ignored.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        copy = try c.decodeIfPresent([String].self, forKey: .copy) ?? []
        setup = try c.decodeIfPresent(String.self, forKey: .setup)
        gate = try c.decodeIfPresent(String.self, forKey: .gate) ?? ""
        failurePattern = try c.decodeIfPresent(String.self, forKey: .failurePattern)
        stack = try c.decodeIfPresent(LaneStack.self, forKey: .stack) ?? .shared
        stackName = try c.decodeIfPresent(String.self, forKey: .stackName)
        main = try c.decodeIfPresent(String.self, forKey: .main)
    }

    /// SHA-256 of `setup`, `gate`, `failurePattern` and `main`, each as written in the file. The first two run as
    /// shell commands; the pattern decides whether a red branch is let through, and `main` where branches are cut
    /// and land, so a pull or an agent's commit must not change them unasked. Length prefixes keep ("ab", "c")
    /// apart from ("a", "bc"). `copy` is left out on purpose: it runs nothing.
    public var commandDigest: String {
        var bytes = Data()
        for part in [setup ?? "", gate, failurePattern ?? "", main ?? ""] {
            let utf8 = Array(part.utf8)
            bytes.append(contentsOf: Array("\(utf8.count):".utf8))
            bytes.append(contentsOf: utf8)
        }
        return SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
    }

    /// Why a `copy` entry is refused, or nil. `.beads` and `.git` never travel (a copied
    /// `beads.db` would become a second task store); the rest would escape the checkout or
    /// mean the whole checkout. The entry is normalised first (`./` parts and trailing
    /// slashes dropped), so `.` and `./` are empty. A glob whose first component could match
    /// either name (`*`, `**`, `.*`, `.b*`) is refused, with the project's own `Glob`, without
    /// case: APFS is case-insensitive. This is a guard on what is saved, not on what is
    /// copied: the copier must still skip both names at any depth.
    public static func copyProblem(_ entry: String) -> String? {
        if entry.hasPrefix("/") { return "copy entry \(entry) is absolute" }
        if entry.contains("..") { return "copy entry \(entry) leaves the checkout" }
        let parts = entry.split(separator: "/").filter { $0 != "." }.map(String.init)
        guard let first = parts.first else { return "copy entry \"\(entry)\" names the whole checkout" }
        for part in parts where [".beads", ".git"].contains(part.lowercased()) {
            return "copy entry \(entry) names \(part)"
        }
        for name in [".beads", ".git"] where Glob.matches(first.lowercased(), name) {
            return "copy entry \(entry) could match \(name)"
        }
        return nil
    }

    /// 1 to 32 of `[a-z0-9-]`: it goes into an agent's prompt and a lock token.
    public static func validStackName(_ name: String) -> Bool {
        (1...32).contains(name.count)
            && name.unicodeScalars.allSatisfy { ($0.value >= 0x61 && $0.value <= 0x7A) || ($0.value >= 0x30 && $0.value <= 0x39) || $0 == "-" }
    }

    /// git's own rules for a branch name (`git check-ref-format --branch`): it goes into git's arguments, and
    /// anybody who can change the repository can change it.
    public static func validBranch(_ name: String) -> Bool {
        guard !name.isEmpty, name != "@", name != "HEAD", !name.hasPrefix("-"), !name.hasSuffix("."), !name.contains(".."), !name.contains("@{"),
              !name.unicodeScalars.contains(where: { $0.value <= 0x20 || $0.value == 0x7F || "~^:?*[\\".unicodeScalars.contains($0) }) else { return false }
        return name.split(separator: "/", omittingEmptySubsequences: false).allSatisfy {
            !$0.isEmpty && !$0.hasPrefix(".") && !$0.hasSuffix(".lock")
        }
    }

    var problem: String? {
        if let bad = copy.lazy.compactMap(Self.copyProblem).first { return bad }
        if let name = stackName, !Self.validStackName(name) { return "stackName must be 1 to 32 of a-z, 0-9 and -" }
        if let main, !Self.validBranch(main) { return "main is not a branch name" }
        return nil
    }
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
        // `v` first, on its own: a newer file must be reported as newer. A `v` that is not a
        // whole number from 1 up cannot be trusted to mean this format at all.
        if let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any], let raw = object["v"] {
            guard let n = raw as? NSNumber, CFGetTypeID(n) != CFBooleanGetTypeID(),
                  n.doubleValue == n.doubleValue.rounded(), n.intValue >= 1 else {
                return .invalid("lanes.json has an unusable version")
            }
            if n.intValue > 1 { return .invalid("written by a newer Flight Deck (v\(n.intValue))") }
        }
        guard let settings = try? JSONDecoder().decode(LaneSettings.self, from: data) else {
            return .invalid("lanes.json is not valid")
        }
        if let problem = settings.problem { return .invalid(problem) }
        return .loaded(settings)
    }

    /// Refuses while the current file is invalid: it is the user's to fix, and a save from
    /// Settings' view would destroy it. Also refuses settings `load` would reject.
    public func save(_ s: LaneSettings, project: URL) throws {
        // Not made again: a project that somebody deleted or moved would come back as an empty folder.
        var isFolder: ObjCBool = false
        guard FileManager.default.fileExists(atPath: project.path, isDirectory: &isFolder), isFolder.boolValue else {
            throw LaneSettingsUnwritable(why: "the project's folder is gone")
        }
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
