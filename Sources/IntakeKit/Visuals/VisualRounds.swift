import Foundation

// What rounds may ask of visuals (spec §11, D16) and what they may not. A round never writes
// `visuals/`: its integrator asks, the ask is recorded in the checkpoint, and ThreadRunner makes
// the visual (or offers it as a suggestion) when it reads the checkpoint.

/// The integrator's `visualRequest`: make a visual for the `fd-visual id=… pending` placeholder
/// it wrote into the plan.
public struct RoundVisualRequest: Codable, Equatable, Sendable {
    public var id: String
    public var kind: String
    public var brief: String
    public var reason: String
    public init(id: String, kind: String, brief: String, reason: String) {
        self.id = id; self.kind = kind; self.brief = brief; self.reason = reason
    }
}

/// The integrator's proposed alternate for a visual that already has a primary: it lands in the
/// filmstrip with an amber outline and its reason (§8), never as the primary.
public struct RoundAlternateProposal: Codable, Equatable, Sendable {
    public var visualID: String
    public var kind: String
    public var brief: String
    public var reason: String
    public init(visualID: String, kind: String, brief: String, reason: String) {
        self.visualID = visualID; self.kind = kind; self.brief = brief; self.reason = reason
    }
}

/// A reviewer's issue aimed at a visual: `{visualID, pin target, issue}` (§11). The issue is the
/// proposed change's own text; this says where on which visual it points. Cross-check clusters
/// it like any other change.
public struct VisualIssueTarget: Codable, Equatable, Sendable {
    public var visualID: String
    /// A node id (diagrams), an element id (comps), or nil for the visual as a whole.
    public var target: String?
    public init(visualID: String, target: String? = nil) { self.visualID = visualID; self.target = target }
}

/// `checkpoints/<n>/visual-requests.json`: what the round that made checkpoint `n` asked for, what
/// the validator refused and why, and which of its seats read the visuals as source only.
/// Written by IntakeRunner with the checkpoint; read by ThreadRunner, which turns each request
/// into a job once (`VisualJobStore.roundsCursor`).
public struct RoundVisualRecord: Codable, Equatable, Sendable {
    public static let fileName = "visual-requests.json"

    public var requests: [RoundVisualRequest]
    public var alternates: [RoundAlternateProposal]
    public var refused: [String]
    /// "codex reviewer": seats whose adapter can't read images headless, so the round gave them
    /// each visual's source and no snapshot (§11).
    public var sourceOnly: [String]?
    /// The agent that makes this round's requests: the round's own integrator, from its rotation
    /// (A2-9). nil on a record written before it; the intake's integrator then.
    public var maker: ModelChoice?
    public init(requests: [RoundVisualRequest] = [], alternates: [RoundAlternateProposal] = [], refused: [String] = [],
                sourceOnly: [String]? = nil, maker: ModelChoice? = nil) {
        self.requests = requests; self.alternates = alternates; self.refused = refused; self.sourceOnly = sourceOnly
        self.maker = maker
    }

    public var isEmpty: Bool { requests.isEmpty && alternates.isEmpty && refused.isEmpty && (sourceOnly ?? []).isEmpty }

    public static func load(checkpoint: Int, tape: TapeStore) -> RoundVisualRecord? {
        let url = tape.checkpointDirectory(checkpoint).appendingPathComponent(fileName)
        return (try? Data(contentsOf: url)).flatMap { try? IntakeJSON.decoder.decode(RoundVisualRecord.self, from: $0) }
    }

    /// The checkpoints that recorded visual requests, ascending.
    public static func checkpoints(in tape: TapeStore) -> [Int] {
        let root = tape.intakeDirectory.appendingPathComponent("checkpoints", isDirectory: true)
        let names = (try? FileManager.default.contentsOfDirectory(atPath: root.path)) ?? []
        return names.compactMap(Int.init).filter {
            FileManager.default.fileExists(atPath: root.appendingPathComponent("\($0)").appendingPathComponent(fileName).path)
        }.sorted()
    }
}

/// D16's rule, checked on an integrator's answer: a round may add a placeholder and ask for its
/// visual, and propose an alternate, but never change a primary, delete a block or edit a
/// revision. A deleted block makes `deleted` non-empty, which refuses the round's plan; a request
/// or alternate that breaks the rule is dropped, with its reason in `refused`.
public enum RoundVisualRules {
    public struct Outcome: Equatable, Sendable {
        public var record: RoundVisualRecord
        /// Visual blocks the plan had before the round and does not have after it.
        public var deleted: [String]
        /// `pending` placeholders the round added with no request kept for them (A2-4).
        public var orphans: [String] = []
    }

    public static func check(before: String, after: String, requests: [RoundVisualRequest], alternates: [RoundAlternateProposal],
                             made: Set<String>, requested: Set<String> = []) -> Outcome {
        let old = PlanVisualFence.blocks(in: before)
        let new = PlanVisualFence.blocks(in: after)
        let newIDs = Set(new.map(\.id.rawValue))
        let pendingAfter = Set(new.filter(\.pending).map(\.id.rawValue))
        var deleted: [String] = []
        for block in old where !newIDs.contains(block.id.rawValue) && !deleted.contains(block.id.rawValue) {
            deleted.append(block.id.rawValue)
        }
        var refused: [String] = []
        var keptRequests: [RoundVisualRequest] = []
        var seen = Set<String>()
        for r in requests {
            guard VisualID.isValid(r.id) else { refused.append("visual request \"\(r.id)\": not a usable id ([a-z0-9._-])."); continue }
            guard !made.contains(r.id) else {
                refused.append("visual request \(r.id): that visual already exists; a round can't replace it. Propose an alternate instead.")
                continue
            }
            guard !requested.contains(r.id) else {
                refused.append("visual request \(r.id): it is already asked for; a round asks once.")
                continue
            }
            guard pendingAfter.contains(r.id) else {
                refused.append("visual request \(r.id): the plan has no ```fd-visual id=\(r.id) pending``` placeholder for it.")
                continue
            }
            guard seen.insert(r.id).inserted else { refused.append("visual request \(r.id): asked for twice."); continue }
            guard !r.kind.isEmpty, !r.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                refused.append("visual request \(r.id): needs a kind and a brief."); continue
            }
            keptRequests.append(r)
        }
        var keptAlternates: [RoundAlternateProposal] = []
        for a in alternates {
            guard made.contains(a.visualID) else {
                refused.append("alternate for \(a.visualID): no such visual has been made yet.")
                continue
            }
            guard !a.kind.isEmpty, !a.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                refused.append("alternate for \(a.visualID): needs a kind and a reason."); continue
            }
            keptAlternates.append(a)
        }
        let oldIDs = Set(old.map(\.id.rawValue))
        let kept = Set(keptRequests.map(\.id))
        var orphans: [String] = []
        for block in new where block.pending && !oldIDs.contains(block.id.rawValue) && !kept.contains(block.id.rawValue)
            && !made.contains(block.id.rawValue) && !requested.contains(block.id.rawValue) && !orphans.contains(block.id.rawValue) {
            orphans.append(block.id.rawValue)
        }
        return Outcome(record: RoundVisualRecord(requests: keptRequests, alternates: keptAlternates, refused: refused),
                       deleted: deleted, orphans: orphans)
    }
}
