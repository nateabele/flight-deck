import Foundation

// Making visuals in ThreadRunner (planning v2 wave 2: spec §9 "Making a visual", §11, D11, D16).
//
// A thread's `makeVisual` / `addAlternate`, or a round's `visualRequest` / proposed alternate,
// becomes a `VisualJob`. A job runs the agent once more (the thread's own session, or a fresh one
// on the intake's integrator for a round's request) with Write confined to its draft folder,
// then the provider's generator, then validation; a failure goes back to the agent with up to
// two retries, and then the block says "couldn't make this visual". A draft that passes becomes
// the immutable `r<n>` and `block.json` names it. ThreadRunner is the only writer of all of it.

/// Checks a turn's visual actions against the catalogue (spec §9 step 1). Each refusal is a
/// sentence the agent's retry can act on, numbered as `ActionValidator`'s are.
public enum VisualActionCheck {
    /// `offers` is nil when this runner has no visual providers at all.
    public static func problems(_ actions: [ThreadAction], offers: [VisualKindOffer]?, agent: AgentID, plan: String,
                                intakeDirectory: URL) -> [String] {
        let store = DiskVisualStore(intakeDirectory: intakeDirectory)
        let inPlan = Set(PlanVisualFence.blocks(in: plan).map(\.id.rawValue))
        var problems: [String] = []
        var asked = Set<String>()
        func kind(_ n: String, _ op: String, _ kind: String) -> Bool {
            guard let offers else { problems.append("\(n) (\(op)): visuals can't be made here."); return false }
            guard let offer = offers.first(where: { $0.kind == kind }) else {
                let known = offers.filter { VisualKindCatalogue.unavailable($0, agent: agent) == nil }.map(\.kind)
                problems.append("\(n) (\(op)): there is no visual kind \"\(kind)\". Choose one of: \(known.joined(separator: ", ")).")
                return false
            }
            if let why = VisualKindCatalogue.unavailable(offer, agent: agent) {
                problems.append("\(n) (\(op)): \(kind) can't be made: \(why).")
                return false
            }
            return true
        }
        for (i, action) in actions.enumerated() {
            let n = "Action \(i + 1)"
            switch action {
            case .makeVisual(let v):
                guard kind(n, "makeVisual", v.kind) else { continue }
                if v.brief.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems.append("\(n) (makeVisual): the brief is empty; say what the visual shows.")
                }
                if let raw = v.visualID {
                    guard let id = VisualID(rawValue: raw) else {
                        problems.append("\(n) (makeVisual): \"\(raw)\" is not a usable visual id ([a-z0-9._-], lowercase).")
                        continue
                    }
                    if store.blockState(id) != nil {
                        problems.append("\(n) (makeVisual): \(raw) already exists; use addAlternate to show it another way.")
                    } else if !inPlan.contains(raw) {
                        problems.append("\(n) (makeVisual): the plan has no placeholder \(raw); leave visualID null for a new visual.")
                    } else if !asked.insert(raw).inserted {
                        problems.append("\(n) (makeVisual): \(raw) is asked for twice.")
                    }
                }
            case .addAlternate(let a):
                guard kind(n, "addAlternate", a.kind) else { continue }
                guard let id = VisualID(rawValue: a.visualID), store.blockState(id) != nil else {
                    problems.append("\(n) (addAlternate): there is no visual \(a.visualID) to add to.")
                    continue
                }
                if a.reason.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    problems.append("\(n) (addAlternate): say why the alternate is worth comparing (reason).")
                }
            default:
                continue
            }
        }
        return problems
    }
}

/// What a visual job's agent is told.
public enum VisualPrompts {
    public static func make(_ job: VisualJob, offer: VisualKindOffer, draft: URL, instructions: String?,
                            project: URL, fresh: Bool) -> String {
        let what = job.alternate
            ? "another way to show the visual `\(job.visualID.rawValue)`, as a \(offer.kind)" + (job.reason.map { " (why: \($0))" } ?? "")
            : "the visual `\(job.visualID.rawValue)`, a \(offer.kind)"
        var s = ""
        if fresh {
            s += "You are making a visual for a plan that Flight Control is shaping. \(AgentVocabulary.rule)\n\n"
                + "The project's repository is \(project.path); read it as you need to.\n\n"
        }
        s += """
        Make \(what).

        What it shows: \(job.brief)

        Write its files into \(draft.path), and nowhere else; you can't write anywhere else.
        - \(offer.entry): the source (\(offer.output)).
        - visual.json: {"title": "<a short title>", "caption": "<one line, or null>", "states": [<state names, or empty>]}.
        """
        if !offer.states.isEmpty {
            s += "\nThe states this kind may show: \(offer.states.joined(separator: ", "))."
        }
        if let instructions, !instructions.isEmpty {
            s += "\n\nHow to write a \(offer.kind) (the provider's instructions):\n\n\(instructions)"
        }
        s += """


        The visual must be self-contained: no links or loads from outside the folder (no http, no CDN), \
        at most 10 MB. When both files are written, answer in the schema with a one-line reply, an empty \
        decision and null actions.
        """
        return s
    }

    public static func retry(_ problems: [String], draft: URL) -> String {
        """
        The visual in \(draft.path) was not accepted:
        \(problems.map { "- \($0)" }.joined(separator: "\n"))

        Fix the files there and answer again.
        """
    }
}

/// The triage visual offer's approvals (§11, D11): the kinds the human ticked in triage's
/// `visual-offer` question, approved for the intake in advance.
public enum VisualOffer {
    public static let questionID = "visual-offer"

    /// An option's id is the kind, or `<kind>#<n>` when two candidates share a kind.
    public static func kind(ofOption id: String) -> String {
        String(id.split(separator: "#", maxSplits: 1, omittingEmptySubsequences: false).first ?? Substring(id))
    }

    /// What triage is told about the offer, with the kinds it may name; empty with none.
    public static func triageRule(_ kinds: [VisualKindOffer]) -> String {
        let usable = kinds.filter { $0.unavailable == nil }
        guard !usable.isEmpty else { return "" }
        return """

        - If the plan would be clearer with diagrams (a flow across components, a protocol's \
          message order, a state machine, a data model), add ONE question with id `\(questionID)`, kind \
          `multi`, `allowOther` true, asking which visuals Flight Control should make. One option per \
          candidate visual: its id is the kind (add `#2`, `#3` for a second of the same kind), its label \
          what the visual shows. Recommend the ones you would make. Leave the question out when no \
          visual would help. The kinds:
        \(usable.map { "  - `\($0.kind)`: \($0.summary)" }.joined(separator: "\n"))
        """
    }

    /// Triage's `visual-offer` question as the human sees it: always `multi` with Other…, each
    /// option a kind that can be made here (others dropped), carrying its cost from the
    /// manifest, scaled for `model` (`scale`), and saying so in its detail.
    public static func decorate(_ questions: [StructuredQuestion], kinds: [VisualKindOffer], model: String) -> [StructuredQuestion] {
        questions.compactMap { q in
            guard q.id == questionID else { return q }
            var offer = q
            offer.kind = .multi
            offer.allowOther = true
            offer.options = q.options.compactMap { option in
                guard let kind = kinds.first(where: { $0.kind == kind(ofOption: option.id) && $0.unavailable == nil }) else { return nil }
                var o = option
                if let base = kind.cost {
                    let factor = scale(model)
                    let cost = StructuredQuestion.Cost(seconds: Int((Double(base.seconds) * factor).rounded()),
                                                       tokens: Int((Double(base.tokens) * factor).rounded()))
                    o.cost = cost
                    // The model the estimate is for, and whose provider makes it (A2-10, A1-8).
                    let text = "about \(cost.seconds) s, \(cost.tokens) tokens with \(model)"
                        + (kind.providerName.isEmpty ? "" : " · \(kind.providerName)")
                    o.detail = o.detail.map { "\($0) · \(text)" } ?? text
                }
                return o
            }
            offer.recommended = offer.recommended.filter { id in offer.options.contains { $0.id == id } }
            offer.cost = offer.options.compactMap(\.cost).reduce(nil) { sum, c in
                StructuredQuestion.Cost(seconds: (sum?.seconds ?? 0) + c.seconds, tokens: (sum?.tokens ?? 0) + c.tokens)
            }
            return offer.options.isEmpty ? nil : offer
        }
    }

    /// How a manifest's estimate scales with the model that makes the visual. A manifest states
    /// one estimate; a larger model thinks longer and a small one less. Coarse on purpose: there
    /// is no price table in Flight Deck, so this scales time and tokens by family, never money.
    public static func scale(_ model: String) -> Double {
        let m = model.lowercased()
        if ["opus", "pro", "max", "-high", "ultra"].contains(where: m.contains) { return 1.5 }
        if ["haiku", "mini", "flash", "nano", "lite", "small"].contains(where: m.contains) { return 0.6 }
        return 1
    }

    public static func approvedKinds(_ intake: Intake) -> Set<String> {
        var kinds = Set<String>()
        for exchange in intake.exchanges {
            guard let offer = exchange.structured?.first(where: { $0.id == questionID }),
                  let answer = exchange.structuredAnswers?.first(where: { $0.questionID == questionID }) else { continue }
            let valid = Set(offer.options.map(\.id))
            kinds.formUnion(answer.selected.filter(valid.contains).map(kind(ofOption:)))
        }
        return kinds
    }
}

// MARK: - The keeper's side: jobs on disk

extension ThreadKeeper {
    /// Folds a visual command. True when `command` was one.
    func applyVisual(_ command: ThreadCommand) throws -> Bool {
        switch command {
        case .makeSuggested(let raw, let jobID):
            guard let id = VisualID(rawValue: raw), var job = jobStore.jobs(id).first(where: { $0.id == jobID }) else { return true }
            try jobStore.approve(job.kind)
            guard job.state == .suggested else { return true }
            job.state = .queued
            try jobStore.upsert(job)
            return true
        case .makePrimary(let raw, let r):
            guard let id = VisualID(rawValue: raw) else { return true }
            try VisualRevisionWriter.makePrimary(id, r: r, intakeDirectory: tapeStore.intakeDirectory)
            return true
        case .snapshots(let raw, let r):
            guard let id = VisualID(rawValue: raw) else { return true }
            try VisualSnapshotInbox.accept(id, r: r, intakeDirectory: tapeStore.intakeDirectory)
            return true
        case .discardEdit(let raw, let staged):
            // The tile goes; the staging checkpoint stays in the canvas.
            store.clearFailure(CanvasCompEditJob(visualID: raw, revision: 0, staged: staged))
            return true
        default:
            return false
        }
    }

    /// A job a dead runner left running is waiting again.
    func settleStrandedJobs() {
        for var job in jobStore.allJobs() where job.state == .running && !runningJobs.contains(job.id) {
            job.state = .queued
            try? jobStore.upsert(job)
        }
    }

    /// A waiting job no turn of its thread is using, marked running. A thread job claims its
    /// thread too, so no turn resumes the same session meanwhile.
    func claimJob() -> VisualJob? {
        guard var job = jobStore.allJobs().first(where: { job in
            // A job whose thread is gone is still claimed, and fails saying so: left queued it
            // would count as work forever and the runner would never exit.
            job.state == .queued && !runningJobs.contains(job.id) && !(job.thread.map(running.contains) ?? false)
        }) else { return nil }
        runningJobs.insert(job.id)
        if let thread = job.thread { running.insert(thread) }
        job.state = .running
        try? jobStore.upsert(job)
        return job
    }

    func jobEnded(_ job: VisualJob) {
        runningJobs.remove(job.id)
        if let thread = job.thread { running.remove(thread) }
        wake()
    }

    func saveJob(_ job: VisualJob) { try? jobStore.upsert(job) }
    func jobs(_ id: VisualID) -> [VisualJob] { jobStore.jobs(id) }

    /// Turns each checkpoint's recorded visual requests into jobs, once (spec §11): made at once
    /// when the kind is approved (in triage, or earlier for this intake), else offered as a
    /// suggested chip with its cost, spending nothing until the human clicks Make it.
    func pickUpRoundRequests(offers catalogue: @Sendable () -> [VisualKindOffer], triageApproved: Set<String>) {
        let cursor = jobStore.roundsCursor()
        let checkpoints = RoundVisualRecord.checkpoints(in: tapeStore).filter { $0 > cursor }
        guard !checkpoints.isEmpty else { return }
        let offers = catalogue()
        let tape = tapeStore.loadTape()
        let approved = triageApproved.union(jobStore.approvedKinds())
        for cp in checkpoints {
            guard let record = RoundVisualRecord.load(checkpoint: cp, tape: tapeStore) else { continue }
            let label = tape.checkpoints.first { $0.id == cp }.map(ThreadWorkspace.label) ?? "checkpoint \(cp)"
            let asks: [(id: String, kind: String, brief: String, reason: String, alternate: Bool)] =
                record.requests.map { ($0.id, $0.kind, $0.brief, $0.reason, false) }
                + record.alternates.map { ($0.visualID, $0.kind, $0.brief, $0.reason, true) }
            for (i, ask) in asks.enumerated() {
                guard let id = VisualID(rawValue: ask.id) else { continue }
                let jobID = VisualIDs.job(checkpoint: cp, index: i)
                let existing = jobStore.jobs(id)
                guard !existing.contains(where: { $0.id == jobID }) else { continue }
                // A placeholder already asked for, by an earlier round or a thread, is not asked
                // for again (A2-5): a second job would spend twice and finish as an alternate.
                if !ask.alternate, existing.contains(where: { !$0.alternate && $0.state != .failed }) { continue }
                let offer = offers.first { $0.kind == ask.kind }
                var job = VisualJob(id: jobID, visualID: id, kind: ask.kind, brief: ask.brief, reason: ask.reason,
                                    alternate: ask.alternate, by: .round(label), checkpoint: cp,
                                    state: approved.contains(ask.kind) ? .queued : .suggested, cost: offer?.cost,
                                    maker: record.maker, createdAt: now())
                // The comp the round was shown, which its comp changes (R3-2, R3-4, NEW-6, NEW-8).
                job.base = DiskVisualStore(intakeDirectory: tapeStore.intakeDirectory).compBase(id)
                if offer == nil || offer?.unavailable != nil {
                    job.state = .failed
                    job.failure = offer?.unavailable ?? "there is no visual kind \(ask.kind)"
                    job.endedAt = now()
                }
                try? jobStore.upsert(job)
            }
        }
        try? jobStore.saveRoundsCursor(checkpoints.max() ?? cursor)
    }
}

// MARK: - The turn's side: queueing and making

extension TurnContext {
    /// A valid turn's visual actions become queued jobs; a new visual also gets its
    /// `fd-visual id=… pending` block in the plan at the thread's anchor, through the thread's
    /// own diff path, accepted at once (D11: a visual asked for in a thread is made without asking).
    func queueVisuals(_ actions: [ThreadAction], id: ThreadID, seq: Int, plan: String, checkpoint: Int,
                      _ keeper: ThreadKeeper) async {
        guard let record = await keeper.record(id) else { return }
        for (i, action) in actions.enumerated() {
            var job: VisualJob
            switch action {
            case .makeVisual(let v):
                let visualID = v.visualID.flatMap(VisualID.init(rawValue:))
                    ?? VisualIDs.make(kind: v.kind, thread: id, turn: seq, action: i)
                let caption = Self.caption(v.brief)
                job = VisualJob(id: VisualIDs.job(thread: id, turn: seq, action: i), visualID: visualID, kind: v.kind,
                                brief: v.brief, caption: caption, by: .thread(id), thread: id, checkpoint: checkpoint,
                                createdAt: now())
                if !PlanVisualFence.blocks(in: plan).contains(where: { $0.id == visualID }) {
                    await placeBlock(visualID, caption: caption, anchor: record.anchor, plan: plan, checkpoint: checkpoint,
                                     thread: id, seq: seq, action: i, keeper)
                }
            case .addAlternate(let a):
                guard let visualID = VisualID(rawValue: a.visualID) else { continue }
                job = VisualJob(id: VisualIDs.job(thread: id, turn: seq, action: i), visualID: visualID, kind: a.kind,
                                brief: a.brief, reason: a.reason, alternate: true, by: .thread(id), thread: id,
                                checkpoint: checkpoint, createdAt: now())
            default:
                continue
            }
            // A turn rerun after a crash finds its job already there, maybe already made.
            if await keeper.jobs(job.visualID).contains(where: { $0.id == job.id }) { continue }
            // The comp the agent is shown, which its comp changes (R3-2, R3-4, NEW-6, NEW-8).
            job.base = DiskVisualStore(intakeDirectory: keeper.tapeStore.intakeDirectory).compBase(job.visualID)
            await keeper.saveJob(job)
        }
    }

    /// The block's caption: the brief's first line, with no run of three backticks or tildes, which
    /// would close the block's fence and swallow the rest of the plan (A1-10).
    static func caption(_ brief: String) -> String {
        let line = brief.split(whereSeparator: \.isNewline).first { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
            .map(String.init) ?? ""
        let safe = line.replacingOccurrences(of: "[`~]{3,}", with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespaces)
        let caption = safe.isEmpty ? "Visual" : safe
        return caption.count > 120 ? String(caption.prefix(119)) + "…" : caption
    }

    /// The pending block, after the paragraph the thread is anchored in (the plan's last one for
    /// a whole-plan thread), as a diff the thread proposes and auto-accepts.
    private func placeBlock(_ visualID: VisualID, caption: String, anchor: ThreadAnchor, plan: String, checkpoint: Int,
                            thread: ThreadID, seq: Int, action: Int, _ keeper: ThreadKeeper) async {
        guard let range = Self.paragraph(for: anchor, in: plan) else { return }
        let old = String(plan[range])
        let fence = "```fd-visual id=\(visualID.rawValue) pending\n\(caption)\n```"
        let diff = ThreadDiff(id: ThreadIDs.diff(thread, turn: seq, action: 1000 + action), thread: thread, turn: seq,
                              checkpoint: checkpoint, anchor: NoteAnchor(checkpoint: checkpoint, selecting: range, in: plan),
                              old: old, new: old + "\n\n" + fence)
        if let existing = await keeper.diffs(thread).first(where: { $0.id == diff.id }), existing.state != .pending { return }
        await keeper.save(diff)
        await keeper.save(await autoAcceptDiff(diff, keeper))
    }

    /// The paragraph holding the anchor's quote, else the plan's last paragraph; only one found
    /// exactly once, since the diff that adds the block is located by its text.
    static func paragraph(for anchor: ThreadAnchor, in plan: String) -> Range<String.Index>? {
        let paragraphs = paragraphRanges(plan)
        var candidates: [Range<String.Index>] = []
        if let note = anchor.note, let hit = note.locate(in: plan),
           let p = paragraphs.first(where: { $0.contains(hit.lowerBound) || $0.upperBound == hit.lowerBound }) {
            candidates.append(p)
        }
        if let last = paragraphs.last { candidates.append(last) }
        for p in candidates {
            if case .success(let r) = ActionValidator.locate(quote: String(plan[p]), prefix: "", suffix: "", in: plan), r == p {
                return p
            }
        }
        return nil
    }

    /// Runs of non-blank lines, outside fenced blocks (a block is never split by the new one).
    static func paragraphRanges(_ plan: String) -> [Range<String.Index>] {
        var out: [Range<String.Index>] = []
        var start: String.Index?
        var end = plan.startIndex
        var fence: PlanVisualFence.Fence?
        var lineStart = plan.startIndex
        while lineStart < plan.endIndex {
            let lineEnd = plan[lineStart...].firstIndex(of: "\n") ?? plan.endIndex
            let line = String(plan[lineStart..<lineEnd])
            let blank = line.trimmingCharacters(in: .whitespaces).isEmpty
            if let f = fence {
                if PlanVisualFence.isClose(line, of: f) { fence = nil }
                end = lineEnd
            } else if let f = PlanVisualFence.fenceOpen(line) {
                if start == nil { start = lineStart }
                fence = f
                end = lineEnd
            } else if blank {
                if let s = start { out.append(s..<end) }
                start = nil
            } else {
                if start == nil { start = lineStart }
                end = lineEnd
            }
            lineStart = lineEnd < plan.endIndex ? plan.index(after: lineEnd) : plan.endIndex
        }
        if let s = start { out.append(s..<end) }
        return out
    }

    /// The jobs a thread's turn just queued, made now.
    func runThreadJobs(_ thread: ThreadID, _ keeper: ThreadKeeper) async {
        let waiting = await keeper.jobStore.allJobs().filter { $0.thread == thread && $0.state == .queued }
        for var job in waiting {
            if Task.isCancelled { return }
            job.state = .running
            await keeper.saveJob(job)
            await runJob(job, keeper)
        }
    }

    func runClaimedJob(_ job: VisualJob, _ keeper: ThreadKeeper) async {
        await runJob(job, keeper)
        await keeper.jobEnded(job)
    }

    /// One job, start to end: draft, agent (with its retries), generator, validation, final.
    func runJob(_ start: VisualJob, _ keeper: ThreadKeeper) async {
        var job = start
        let directory = keeper.tapeStore.intakeDirectory
        func fail(_ why: String) async {
            job.state = .failed
            job.failure = why
            job.endedAt = now()
            await keeper.saveJob(job)
        }
        // A rerun after a crash (A1-3, A2-6, NEW-1). The revision this job reserved is published:
        // it is the job's only when its manifest names this job (else another maker took the number,
        // and the job takes a new one); then it is finished, never made again or replaced.
        //
        // Or its draft holds a `manifest.json`: an attempt passed and a stop cut the publish short
        // (NEW-2), or the agent, which writes that folder, put one there. It is never trusted (R2-3):
        // it is removed, and the draft is checked again below, after its kind and maker, by the whole
        // validator, before any agent runs; only what passes is published, with a manifest written now.
        var resumed = false
        if let r = start.revision {
            let published = DiskVisualStore(intakeDirectory: directory).revision(job.visualID, r: r)
            let found = VisualJobStore(intakeDirectory: directory).draftDirectory(job.visualID, r: r).appendingPathComponent("manifest.json")
            if let published, Self.isOwn(published.manifest, job) {
                try? VisualRevisionWriter.list(job.visualID, r: r, kind: job.kind, job: job, intakeDirectory: directory)
                return await finished()
            } else if published != nil {
                // Another maker's revision: this job takes a new number, and its base again (below).
                job.revision = nil
                job.base = nil
                job.baseCheckpoint = nil
                job.movedFrom = nil
            } else if FileManager.default.fileExists(atPath: found.path) {
                try? FileManager.default.removeItem(at: found)
                resumed = true
            }
        }
        func finished() async {
            job.state = .done
            job.failure = nil
            job.endedAt = now()
            await keeper.saveJob(job)
            await unmarkPending(job, keeper)
        }
        guard let host = visualHost else { return await fail("visuals can't be made here") }
        guard let offer = offers.first(where: { $0.kind == job.kind }) else { return await fail("there is no visual kind \(job.kind)") }
        if let why = offer.unavailable { return await fail(why) }

        // Who makes it: the thread's agent in its own session, or a round's integrator fresh.
        var choice: ModelChoice
        var session: String?
        if let thread = job.thread {
            guard let record = await keeper.record(thread) else { return await fail("its thread is gone") }
            choice = ModelChoice(agent: record.agent, model: record.model, effort: record.effort)
            session = record.sessionID
        } else {
            guard let maker = job.maker ?? intake.roundConfig?.integrator else { return await fail("the intake has no integrator to make it") }
            choice = maker
            session = job.sessionID
        }
        guard HeadlessCommand.threadConfinesWrites(choice.agent) else { return await fail(VisualKindCatalogue.agentCannotMakeVisuals) }

        // The comp the agent is shown, which a comp's delta goes onto (R3-2, R3-4, NEW-6): set when the job
        // was made; a job made before that takes it now (the comp primary, else the newest comp), and keeps it. A comp job
        // records the checkpoint its attempts go back to before attempt 1: that comp's, or with none, its
        // own anchor at the canvas head (NEW-5), which a rerun reuses.
        if job.baseCheckpoint == nil, job.base == nil { job.base = DiskVisualStore(intakeDirectory: directory).compBase(job.visualID) }
        if offer.output == "canvas", job.baseCheckpoint == nil {
            job.baseCheckpoint = job.base.map { CanvasCompFiles.checkpointID(visualID: job.visualID.rawValue, revision: $0) }
                ?? CanvasCompAttempt.anchorID(visualID: job.visualID.rawValue, job: job.id)
        }

        // The revision and its draft are chosen under the visual's lock (A1-4): one past every
        // revision, draft and revision another job holds, so two jobs on one visual never share
        // a number or a folder. A job keeps its own draft across a crash, and only its own.
        var r: Int
        var draft: URL
        do {
            (r, draft) = try VisualLock.with(job.visualID, intakeDirectory: directory) { [job] in
                let jobs = VisualJobStore(intakeDirectory: directory)
                if let reserved = job.revision {
                    let mine = jobs.draftDirectory(job.visualID, r: reserved)
                    // A move to `reserved` that stopped before the draft moved: the draft is adopted.
                    if let from = job.movedFrom, from != reserved {
                        let theirs = jobs.draftDirectory(job.visualID, r: from)
                        if FileManager.default.fileExists(atPath: theirs.path) {
                            try? FileManager.default.removeItem(at: mine)
                            try FileManager.default.moveItem(at: theirs, to: mine)
                        }
                    }
                    if FileManager.default.fileExists(atPath: mine.path) { return (reserved, mine) }
                    return (reserved, try VisualDraft.prepare(job.visualID, r: reserved, offer: offer, intakeDirectory: directory))
                }
                // The one allocation rule, which counts queued comp edits too (NEW-1).
                let next = VisualDraft.nextFreeRevision(job.visualID, in: directory, excludingJob: job.id)
                return (next, try VisualDraft.prepare(job.visualID, r: next, offer: offer, intakeDirectory: directory))
            }
        } catch { return await fail("could not make its draft folder: \(error)") }
        job.revision = r
        await keeper.saveJob(job)

        /// A failure no agent retry can fix: the job fails with it.
        var fatal: String?
        let author = job.by.kind == "round" ? "round" : "thread"
        /// The draft as it stands: the canvas or the generator run on it, then the whole validator. A comp
        /// is an attempt under its own staging checkpoint until it validates; only then is it kept as
        /// `<visual>-r<n>` (R3-1), taking the next free number while another writer holds the one tried.
        func check() async -> Result<ValidatedDraft, VisualProblems> {
            guard offer.output == "canvas" else {
                switch await host.generate(offer, draft: draft, intake: intake.id, visualID: job.visualID, revision: r) {
                case .failed(let why): return .failure(VisualProblems([why]))
                case .taken: return .failure(VisualProblems(["the provider answered as a canvas would"]))
                case .nothingToRun, .generated, .comp: return VisualDraftValidator.validate(draft: draft, offer: offer)
                }
            }
            // Only the canvas writes a comp's reference, export and snapshots (NEW-3).
            VisualDraft.clearCanvasOutput(draft)
            let anchor = CanvasCompAttempt.anchorID(visualID: job.visualID.rawValue, job: job.id)
            let attempt = CanvasCompAttempt(visualID: job.visualID.rawValue, base: job.baseCheckpoint ?? anchor,
                                            anchors: (job.baseCheckpoint ?? anchor) == anchor,
                                            staging: CanvasCompAttempt.stagingID(visualID: job.visualID.rawValue, job: job.id, attempt: max(job.attempts, 1)),
                                            author: author)
            // A comp's canvas has one head: its job takes its turn on it (R2-2).
            let made = await onCanvas(job.visualID.rawValue, keeper) { [r, draft] in
                await host.generate(offer, draft: draft, intake: intake.id, visualID: job.visualID, revision: r, attempt: attempt)
            }
            guard case .comp(let tried) = made else {
                if case .failed(let why) = made { return .failure(VisualProblems([why])) }
                return .failure(VisualProblems(["the canvas made no comp"]))
            }
            if case .failure(let found) = VisualDraftValidator.validate(draft: draft, offer: offer, comp: tried) { return .failure(found) }
            let first = r
            for hop in 1...Self.keepHops {
                let kept = await onCanvas(job.visualID.rawValue, keeper) { [r, draft] in
                    await host.keepComp(intake: intake.id, attempt: attempt, revision: r, draft: draft)
                }
                switch kept {
                case .comp(let result):
                    return VisualDraftValidator.validate(draft: draft, offer: offer, comp: result)
                case .failed(let why):
                    return .failure(VisualProblems([why]))
                case .nothingToRun, .generated:
                    return .failure(VisualProblems(["the canvas kept nothing"]))
                case .taken:
                    // The canvas holds this number for someone else (a human edit that failed after the canvas
                    // kept it): the next number free on disk and in the canvas, the edits' rule. The move is
                    // recorded before the draft moves, so a stop between the two adopts the draft.
                    let from = r
                    guard hop < Self.keepHops else {
                        fatal = Self.heldMessage(job.visualID.rawValue, first: first, last: from)
                        return .failure(VisualProblems([fatal ?? ""]))
                    }
                    do {
                        let next = try VisualLock.with(job.visualID, intakeDirectory: directory) { [job] in
                            let next = max(VisualDraft.nextFreeRevision(job.visualID, in: directory, excludingJob: job.id), from + 1)
                            // Held from now on: `nextFreeRevision` counts drafts.
                            try FileManager.default.createDirectory(at: VisualJobStore(intakeDirectory: directory).draftDirectory(job.visualID, r: next),
                                                                    withIntermediateDirectories: false)
                            return next
                        }
                        job.revision = next
                        job.movedFrom = from
                        await keeper.saveJob(job)
                        draft = try VisualLock.with(job.visualID, intakeDirectory: directory) { [draft] in
                            let moved = VisualJobStore(intakeDirectory: directory).draftDirectory(job.visualID, r: next)
                            try FileManager.default.removeItem(at: moved)
                            try FileManager.default.moveItem(at: draft, to: moved)
                            return moved
                        }
                        r = next
                    } catch {
                        fatal = "couldn't take another revision number: \(error)"
                        return .failure(VisualProblems([fatal ?? ""]))
                    }
                default:
                    return .failure(VisualProblems(["the canvas kept nothing"]))
                }
            }
            return .failure(VisualProblems(["the canvas kept nothing"]))
        }
        func keep(_ validated: ValidatedDraft) async {
            do {
                try VisualRevisionWriter.finalize(validated, draft: draft, id: job.visualID, r: r, offer: offer, job: job,
                                                  intakeDirectory: directory)
            } catch { return await fail("couldn't keep the visual: \(error)") }
            await finished()
        }
        if resumed {
            if case .success(let validated) = await check() { return await keep(validated) }
            if let fatal { return await fail(fatal) }
        }

        let instructions = offer.readInstructions()
        let account = RunnerAccounts.load(from: directory)?.entry(for: choice)
        var prompt = VisualPrompts.make(job, offer: offer, draft: draft, instructions: instructions, project: project,
                                        fresh: session == nil)
        var problems: [String] = []
        while job.attempts <= ThreadRunner.retries {
            if Task.isCancelled { return }
            job.attempts += 1
            await keeper.saveJob(job)
            let runs = job.thread.map { keeper.store.runDirectory($0, name: "visual-\(job.id)-\(job.attempts)") }
                ?? TapeStore(intakeDirectory: directory).visualsDirectory(job.visualID)
                    .appendingPathComponent("runs", isDirectory: true).appendingPathComponent("\(job.id)-\(job.attempts)")
            let activity = job.thread.map { keeper.store.activityURL($0) }
                ?? TapeStore(intakeDirectory: directory).visualsDirectory(job.visualID).appendingPathComponent("activity.json")
            let request = ThreadTurnRequest(
                thread: job.thread ?? ThreadID(raw: ThreadIDs.stable("visual-job\u{0}\(job.id)")),
                agent: choice.agent, model: choice.model, effort: choice.effort, project: project,
                readable: [TapeStore(intakeDirectory: directory).visualsRoot], prompt: prompt, resumeSessionID: session,
                runDirectory: runs, activityURL: activity, account: account?.ref, accountID: account?.accountID, writable: draft)
            let outcome: ThreadTurnOutcome
            let overrun = Tripwire()
            do { outcome = try await runCapped(request, draft: draft, overrun: overrun) }
            catch is CancellationError {
                if overrun.tripped {
                    return await fail("the draft passed \(VisualDraftValidator.maxBytes) bytes or \(VisualDraftValidator.maxFiles) files "
                                      + "while the agent was writing it, so the agent was stopped")
                }
                job.attempts -= 1; await keeper.saveJob(job); return
            }
            catch { return await fail("couldn't run the agent: \(error)") }
            switch outcome {
            case .failed(let diagnosis, let s):
                if let s { session = s }
                await rememberSession(session, job: &job, keeper)
                return await fail("couldn't run the agent: \(diagnosis.detail)")
            case .malformed(_, let s):
                if let s { session = s }
            case .answered(_, let s):
                session = s
            }
            await rememberSession(session, job: &job, keeper)

            switch await check() {
            case .failure(let found):
                if let fatal { return await fail(fatal) }
                problems = found.problems
                prompt = VisualPrompts.retry(problems, draft: draft)
            case .success(let validated):
                return await keep(validated)
            }
        }
        await fail(problems.joined(separator: " "))
    }

    /// How many numbers a comp's keep tries before it fails, saying which were held.
    static let keepHops = 8
    static func heldMessage(_ visualID: String, first: Int, last: Int) -> String {
        "couldn't take a revision number: the canvas holds r\(first) to r\(last) of \(visualID) for other edits"
    }

    /// A revision is this job's only when its manifest names the job (or, written before manifests
    /// named one, the same maker and never the human).
    static func isOwn(_ manifest: VisualManifest, _ job: VisualJob) -> Bool {
        if let owner = manifest.job { return owner == job.id }
        return manifest.madeBy == job.by && manifest.madeBy != .you
    }

    /// The agent's run, stopped as soon as its draft passes the limits validation would refuse
    /// (A1-14): a runaway agent can't fill the disk before the check at the end.
    private func runCapped(_ request: ThreadTurnRequest, draft: URL, overrun: Tripwire) async throws -> ThreadTurnOutcome {
        let run = Task { try await executor.run(request) }
        let watch = Task {
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(200))
                let used = VisualDraft.usage(draft)
                if used.bytes > VisualDraftValidator.maxBytes || used.files > VisualDraftValidator.maxFiles {
                    overrun.trip()
                    run.cancel()
                    return
                }
            }
        }
        defer { watch.cancel() }
        return try await withTaskCancellationHandler { try await run.value } onCancel: { run.cancel() }
    }

    /// A thread's visual, once its first revision is made, takes `pending` off its fence through
    /// the thread's own auto-accepted diff (ruling A2-1b). A round's fence keeps the word; a block
    /// with a stored primary counts as made whatever its fence says (A2-1a).
    private func unmarkPending(_ job: VisualJob, _ keeper: ThreadKeeper) async {
        guard let thread = job.thread, !job.alternate else { return }
        let tapeStore = keeper.tapeStore
        guard let head = tapeStore.headPlanCheckpoint(in: tapeStore.loadTape()),
              let plan = tapeStore.effectivePlan(checkpoint: head) else { return }
        let latest = tapeStore.commands(after: tapeStore.loadTape().ackedCommandSeq).compactMap { envelope -> String? in
            switch envelope.command {
            case .editPlan(head, let md), .applyThreadDiff(_, _, head, let md): md
            default: nil
            }
        }.last ?? plan
        guard let (range, line) = Self.pendingFence(job.visualID, in: latest) else { return }
        let unpended = line.replacingOccurrences(of: " pending", with: "")
        let diff = ThreadDiff(id: ThreadIDs.stable("unpend\u{0}\(thread.raw.uuidString)\u{0}\(job.id)"), thread: thread,
                              checkpoint: head, anchor: NoteAnchor(checkpoint: head, selecting: range, in: latest),
                              old: line, new: unpended)
        if let existing = await keeper.diffs(thread).first(where: { $0.id == diff.id }), existing.state != .pending { return }
        await keeper.save(diff)
        await keeper.save(await autoAcceptDiff(diff, keeper))
    }

    /// The `fd-visual id=<id> pending` opening line of `id`'s block, and where it is.
    static func pendingFence(_ id: VisualID, in plan: String) -> (Range<String.Index>, String)? {
        var start = plan.startIndex
        while start < plan.endIndex {
            let end = plan[start...].firstIndex(of: "\n") ?? plan.endIndex
            let line = String(plan[start..<end])
            if let open = PlanVisualFence.fenceOpen(line), let v = PlanVisualFence.parse(open.info), v.id == id.rawValue, v.pending {
                return (start..<end, line)
            }
            start = end < plan.endIndex ? plan.index(after: end) : plan.endIndex
        }
        return nil
    }

    /// A thread job's session is the thread's, kept on the thread; a round job keeps its own.
    private func rememberSession(_ session: String?, job: inout VisualJob, _ keeper: ThreadKeeper) async {
        guard let session else { return }
        if let thread = job.thread { await keeper.update(thread) { $0.sessionID = session } } else { job.sessionID = session }
    }
}

/// Set once, read from any task: that a job's agent was stopped for writing past the limits.
final class Tripwire: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    func trip() { lock.withLock { value = true } }
    var tripped: Bool { lock.withLock { value } }
}
