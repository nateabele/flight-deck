import Foundation
import HostKit
import IntakeKit

/// `flightdeck provider check DIR --sample` (spec §9's last bullet, deferred by K-R6): makes one
/// sample visual per kind with a cheap model, through the same steps planning takes — a draft
/// folder with the kind's assets, the agent writing into it with Write confined there, the
/// generator in the sandbox, and `VisualDraftValidator` — with the same two retries. It spends
/// tokens, so it runs only when asked.
public enum ProviderSample {
    /// The cheap model a sample is made with: claude's Haiku, whose Write can be confined to the
    /// draft (`HeadlessCommand.threadConfinesWrites`).
    public static let defaultChoice = ModelChoice(agent: .claude, model: "haiku", effort: "")

    /// One line per kind, and how many passed. `executor` is the agent (`ThreadTurnExecutor` for
    /// the real CLI, a scripted one in tests); `sandbox` runs a generator.
    public static func run(folder: URL, executor: any ThreadTurnExecuting, choice: ModelChoice = defaultChoice,
                           sandbox: ProviderSandbox = ProviderSandbox(),
                           scratch: URL = FileManager.default.temporaryDirectory) async -> (lines: [String], passed: Int, failed: Int) {
        guard let manifest = try? ProviderManifestParser.load(folder: folder).manifest else {
            return (["sample: skipped; the manifest did not load"], 0, 0)
        }
        // Exactly the named folder (A1-13): a sibling with the same provider id or kind ids can't
        // stand in for it. The author asked for this by name, so it is read as the user's
        // (`.user`), as `--run-samples` does, and its generator runs without a repo approval.
        let provider = ResolvedProvider(id: manifest.id, manifest: manifest, source: .user, folder: folder, trust: .user,
                                        problems: [], digest: nil)
        let host = ProviderHost(registry: ProviderRegistry(userRoot: nil, bundledRoot: nil,
                                                           trustStore: ProviderTrustStore(directory: scratch)),
                                disabled: { [] }, sandbox: sandbox)
        let offers = host.offers(for: provider)
        var lines: [String] = []
        var passed = 0, failed = 0
        let root = scratch.appendingPathComponent("fd-provider-sample-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: root) }
        for offer in offers {
            if let why = offer.unavailable {
                lines.append("sample \(offer.kind): skipped; \(why)")
                continue
            }
            let id = VisualID(rawValue: "sample") ?? VisualID(rawValue: "s")!
            let intake = root.appendingPathComponent(offer.kind, isDirectory: true)
            do {
                try FileManager.default.createDirectory(at: intake, withIntermediateDirectories: true)
                let draft = try VisualDraft.prepare(id, r: 1, offer: offer, intakeDirectory: intake)
                let problems = await make(offer, draft: draft, id: id, intake: intake, host: host, executor: executor, choice: choice)
                if problems.isEmpty {
                    passed += 1
                    let files = ((try? FileManager.default.contentsOfDirectory(atPath: draft.path)) ?? []).sorted()
                    lines.append(ProviderCheck.clean("sample \(offer.kind): ok, made \(files.joined(separator: ", ")) with \(choice.model)"))
                } else {
                    failed += 1
                    lines.append(ProviderCheck.clean("error: sample \(offer.kind): \(problems.joined(separator: " "))"))
                }
            } catch {
                failed += 1
                lines.append(ProviderCheck.clean("error: sample \(offer.kind): \(error)"))
            }
        }
        // A provider with kinds that sampled none has not been checked (A1-13).
        if passed == 0, failed == 0, !offers.isEmpty {
            lines.append("error: no kind was sampled")
            failed = 1
        }
        return (lines, passed, failed)
    }

    /// The agent, then the generator, then validation, as `ThreadRunner` makes a round's visual:
    /// a fresh session, then up to two retries on it with the problems. Empty when it passed.
    static func make(_ offer: VisualKindOffer, draft: URL, id: VisualID, intake: URL, host: ProviderHost,
                     executor: any ThreadTurnExecuting, choice: ModelChoice) async -> [String] {
        let job = VisualJob(id: "sample", visualID: id, kind: offer.kind, brief: "A small, typical example of: \(offer.summary)",
                            by: .you, checkpoint: 0, createdAt: Date())
        let instructions = offer.readInstructions()
        var prompt = VisualPrompts.make(job, offer: offer, draft: draft, instructions: instructions, project: intake, fresh: true)
        var session: String?
        var problems: [String] = []
        for attempt in 1...(1 + ThreadRunner.retries) {
            let runs = intake.appendingPathComponent("runs", isDirectory: true).appendingPathComponent("\(attempt)")
            let request = ThreadTurnRequest(thread: ThreadID(), agent: choice.agent, model: choice.model, effort: choice.effort,
                                            project: intake, readable: [], prompt: prompt, resumeSessionID: session,
                                            runDirectory: runs, activityURL: intake.appendingPathComponent("activity.json"),
                                            writable: draft)
            let outcome: ThreadTurnOutcome
            do { outcome = try await executor.run(request) } catch { return ["the agent didn't run: \(error)"] }
            switch outcome {
            case .failed(let diagnosis, _): return ["the agent failed: \(diagnosis.detail)"]
            case .malformed(_, let s): session = s ?? session
            case .answered(_, let s): session = s
            }
            var comp: CanvasCompResult?
            let sample = CanvasCompAttempt(visualID: id.rawValue, base: CanvasCompAttempt.anchorID(visualID: id.rawValue, job: "sample"), anchors: true,
                                           staging: CanvasCompAttempt.stagingID(visualID: id.rawValue, job: "sample", attempt: attempt), author: "round")
            switch await host.generate(offer, draft: draft, intake: UUID(), visualID: id, revision: 1, attempt: sample) {
            case .nothingToRun, .generated: break
            case .comp(let made): comp = made
            case .failed(let why):
                problems = [why]
                prompt = VisualPrompts.retry(problems, draft: draft)
                continue
            case .taken:
                // Only keeping takes a number, and a sample is never kept.
                return ["the canvas already holds revision 1 of the sample"]
            }
            switch VisualDraftValidator.validate(draft: draft, offer: offer, comp: comp) {
            case .success: return []
            case .failure(let found):
                problems = found.problems
                prompt = VisualPrompts.retry(problems, draft: draft)
            }
        }
        return problems
    }
}
