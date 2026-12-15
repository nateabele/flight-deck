import FleetKit
import Foundation

/// The phone's Flight Control state beside the fleet: known summaries for banner transitions,
/// the banner queue, open intakes' detail models, and a small plan cache (spec §7).
@MainActor
@Observable
final class FlightControlModel {
    static let planCacheLimit = 4
    private(set) var banners: [IntakeBanner] = []
    /// The intake whose screens are on top (the most recent to appear); its banner is
    /// suppressed. Derived from `enter`/`leave`, never assigned.
    private(set) var onScreen: UUID?
    /// Mac clock − phone clock, from the most recent detail any intake screen fetched. The
    /// Sessions list has no detail of its own to learn it from, and a row counting with 0 while
    /// the intake screen counts with the real skew shows two different times for one clock.
    private(set) var macClockOffset: TimeInterval = 0
    @ObservationIgnored private var presence: [UUID: Int] = [:]
    @ObservationIgnored private var entered: [UUID] = []
    @ObservationIgnored private var known: [UUID: WireIntakeSummary] = [:]
    @ObservationIgnored private var details: [UUID: IntakeDetailModel] = [:]
    @ObservationIgnored private var plans: [String: WireIntakePlan] = [:]
    @ObservationIgnored private var planOrder: [String] = []
    @ObservationIgnored private weak var fetcher: IntakeFetching?
    @ObservationIgnored private weak var commander: IntakeCommanding?
    @ObservationIgnored private var commandModels: [UUID: IntakeCommandModel] = [:]
    @ObservationIgnored private var reviewModels: [UUID: IntakeReviewModel] = [:]
    @ObservationIgnored private var answerForms: [UUID: AnswerFormModel] = [:]
    @ObservationIgnored private var threadOutboxes: [UUID: ThreadOutboxModel] = [:]
    @ObservationIgnored private let answerDrafts: AnswerDraftStore?
    @ObservationIgnored private let receivedAt: () -> Date

    /// `commander` defaults to nil so callers that never send (tests, the render harness) still
    /// compile; with none, every send completes `.disconnected`. With no `answerDrafts`, answers
    /// chosen on the phone are kept only while the app runs.
    init(fetcher: IntakeFetching, commander: IntakeCommanding? = nil, answerDrafts: AnswerDraftStore? = nil,
         receivedAt: @escaping () -> Date = Date.init) {
        self.fetcher = fetcher
        self.commander = commander
        self.answerDrafts = answerDrafts
        self.receivedAt = receivedAt
    }

    /// One of an intake's screens appeared. Counted, because a pushed child can appear before
    /// its parent disappears.
    /// Also drops the intake's queued banners: one queued before its screen opened would
    /// otherwise drop over that screen, or linger to announce what was just read.
    func enter(_ id: UUID) {
        banners.removeAll { $0.id == id }
        presence[id, default: 0] += 1
        entered.removeAll { $0 == id }
        entered.append(id)
        onScreen = entered.last
    }

    func leave(_ id: UUID) {
        guard let count = presence[id] else { return }
        if count > 1 { presence[id] = count - 1 } else { presence[id] = nil; entered.removeAll { $0 == id } }
        onScreen = entered.last
    }

    /// A snapshot (connect, resync): learn everything, announce nothing (Review Focus #3).
    func baseline(_ fleet: FleetSnapshot) {
        known = [:]
        for project in fleet.projects { for s in project.intakes ?? [] { known[s.id] = s } }
        dropSettledLandings()
    }

    /// A live `project.intakes` event, heard after the connector folded it into `fleet`.
    func intakesChanged(project: UUID, intakes: [WireIntakeSummary]?, fleet: FleetSnapshot) {
        let folded = fleet.projects.first { $0.id == project }
        let fresh = BannerPolicy.banners(previous: known, next: intakes ?? [], swarms: folded?.swarms ?? [],
                                         project: folded?.name ?? "", onScreen: onScreen)
        for s in intakes ?? [] { known[s.id] = s }
        dropSettledLandings()
        banners.removeAll { b in fresh.contains { $0.id == b.id } }
        banners.append(contentsOf: fresh)
    }

    /// A stopped landing's banner asks for something that is done once the landing goes on or lands.
    private func dropSettledLandings() {
        banners.removeAll { $0.isLanding && known[$0.id]?.landingNeedsYou != true }
    }

    /// A live `project.swarms` event. It can come after the intake's own, and it alone says why a
    /// landing stopped, so a banner still up for one gets its reason here.
    func swarmsChanged(_ swarms: [WireSwarm]) {
        guard !banners.isEmpty else { return }
        banners = banners.map { banner in
            guard banner.isLanding, let s = known[banner.id], LandingStyle.reason(for: s.id, in: swarms) != nil else { return banner }
            return BannerPolicy.landingStopped(s, swarms: swarms, project: banner.project)
        }
    }

    /// Forget everything learned from one pairing (unpair): queued banners, the on-screen
    /// suppression, the last-seen intakes and cached detail/plan bodies. Intake content is this
    /// pairing's, and a stale `known` would let the next Mac's first snapshot diff against it.
    func reset() {
        banners = []
        presence = [:]
        entered = []
        onScreen = nil
        known = [:]
        details = [:]
        for m in commandModels.values { m.cancelAll() }
        commandModels = [:]
        reviewModels = [:]
        answerForms = [:]
        threadOutboxes = [:]
        purgeAnswerDrafts()
        plans = [:]
        planOrder = []
    }

    func dismissBanner(_ id: UUID) { banners.removeAll { $0.id == id } }

    func detailModel(for id: UUID) -> IntakeDetailModel {
        if let m = details[id] { return m }
        let m = IntakeDetailModel(id: id, fetcher: fetcher!, receivedAt: receivedAt) { [weak self] offset in
            self?.macClockOffset = offset
        }
        details[id] = m
        return m
    }

    /// One command model per intake, so in-flight state and the last failure survive the intake's
    /// screens being pushed and popped.
    func commands(for id: UUID) -> IntakeCommandModel {
        if let m = commandModels[id] { return m }
        let m = IntakeCommandModel(intake: id, commander: commander)
        commandModels[id] = m
        return m
    }

    /// One review model per intake, so the read, the Send Back draft and an open confirmation
    /// survive the task screens being pushed and popped. Reads need a fetcher that can (`FleetModel`
    /// can; a test stub that does not conform reads nothing).
    func reviewModel(for id: UUID) -> IntakeReviewModel {
        if let m = reviewModels[id] { return m }
        let m = IntakeReviewModel(id: id, fetcher: fetcher as? ReviewFetching)
        reviewModels[id] = m
        return m
    }

    /// What was chosen for one pairing's questions is that pairing's: dropped on unpair and on
    /// adopting a new pairing, with `DraftStore`'s drafts.
    func purgeAnswerDrafts() { answerDrafts?.purgeAll() }

    /// One answer form per intake, beside its command model, so a sent round still reads
    /// "Sending…" after its screen is popped and pushed again.
    func answerForm(for id: UUID) -> AnswerFormModel {
        if let m = answerForms[id] { return m }
        let m = AnswerFormModel(intake: id, drafts: answerDrafts)
        answerForms[id] = m
        return m
    }

    /// One thread outbox per intake, shared by the reader (which draws its cards) and the thread
    /// screen (which draws pending messages), so an ask sent from one is seen by the other.
    func threadOutbox(for id: UUID) -> ThreadOutboxModel {
        if let m = threadOutboxes[id] { return m }
        let m = ThreadOutboxModel()
        threadOutboxes[id] = m
        return m
    }

    /// One thread's page on demand: threads' turns are never pushed. `.disconnected` when the
    /// fetcher cannot read threads (a test stub).
    func thread(_ intake: UUID, threadID: UUID, since: Int?,
                then completion: @escaping (Result<WireThreadPage, FleetRequestError>) -> Void) {
        guard let reader = fetcher as? ThreadFetching else { return completion(.failure(.disconnected)) }
        reader.intakeThread(intake, threadID: threadID, since: since, then: completion)
    }

    /// Contract: the HEAD is always requested with `checkpoint: nil`, never looked up in the cache,
    /// and its reply overwrites the cached entry for the checkpoint it turned out to be. Mac-side
    /// plan edits land at the head, and an explicit-checkpoint key cannot revalidate (the phone
    /// learns `editsVersion` only from a reply), so explicit checkpoints are for older rounds,
    /// whose plans do not change, and stay cached (LRU, `planCacheLimit`).
    func plan(_ intake: UUID, checkpoint: Int?, changes: Bool,
              then completion: @escaping (Result<WireIntakePlan, FleetRequestError>) -> Void) {
        let key = checkpoint.map { "\(intake)/\($0)/\(changes)" }
        if let key, let cached = plans[key] {
            planOrder.removeAll { $0 == key }; planOrder.append(key)
            return completion(.success(cached))
        }
        guard let fetcher else { return completion(.failure(.disconnected)) }
        fetcher.intakePlan(intake, checkpoint: checkpoint, changes: changes) { [weak self] result in
            if let self, case .success(let plan) = result {
                let stored = key ?? "\(intake)/\(plan.checkpoint)/\(changes)"
                self.plans[stored] = plan
                self.planOrder.removeAll { $0 == stored }; self.planOrder.append(stored)
                while self.planOrder.count > Self.planCacheLimit { self.plans.removeValue(forKey: self.planOrder.removeFirst()) }
            }
            completion(result)
        }
    }
}
