import Foundation
import IntakeKit

/// The landing service of the real app, and the Integrator it asks.
@MainActor
struct LiveLandings {
    let service: LandingService
    let integrator: LandingAgent

    init(store: SessionStore, swarm: SwarmService, routing: RoutingService, preferences: PreferencesStore?, now: @escaping () -> Date) {
        let root = store.resolvedSwarmsRoot
        let tests = root.appendingPathComponent("landing-tests", isDirectory: true)
        let git = store.landingGit, visibility = store.laneVisibility
        /// What each intake was planned over, which does not change.
        var plannedOver: [UUID: GraphSnapshot] = [:]

        let service = LandingService(
            swarms: swarm,
            inputs: .init(
                settings: { [weak store] in store?.laneReadiness($0) ?? .notSetUp },
                graph: { [weak store] in store?.intakeService.projectGraph($0) },
                closedWaves: { [weak store] id, project, also in
                    guard let intakes = store?.intakeService, let graph = intakes.projectGraph(project) else { return nil }
                    // In the Trash, with its plan. Its branch lands once it can do nothing more.
                    guard intakes.intake(id) != nil else { return [:] }
                    if plannedOver[id] == nil { plannedOver[id] = intakes.triageGraph(id) }
                    // With no plan there are no waves. It lands when it can do nothing more.
                    var live = graph.beads
                    for task in also { live[task]?.status = "closed" }
                    guard let set = intakes.releasedTaskSet(id, graph: plannedOver[id], live: live) else { return [:] }
                    return WaveProgress.finished(set)
                },
                owners: { [weak store] project in
                    guard let intakes = store?.intakeService, let graph = intakes.projectGraph(project) else { return [:] }
                    return SwarmMembership.everyOwner(intakes.releasedIntakes(inProject: project), graph: graph)
                },
                reach: { [weak store] id in
                    guard let intakes = store?.intakeService, intakes.intake(id) != nil else { return .trashed }
                    return intakes.isArchived(id) ? .archived : .planned
                },
                closed: { visibility.closed(project: $0) },
                unread: { await visibility.unread($1, project: $0) },
                message: { [weak swarm] in await swarm?.host?.tellAgent($0, $1) ?? false },
                alert: { [weak store] id, project, title, body in
                    store?.notifier?.notify(sessionID: id, title: title, subtitle: URL(fileURLWithPath: project).lastPathComponent, body: body)
                },
                environment: { [weak store] in
                    GateRunner.environment(base: await LandingGit.loginEnvironment(), socket: store?.controlSocket?.path ?? "", shims: nil)
                },
                mayManage: { [weak store] in Self.mayManage($0, $1, in: store, level: ControlScope.flightControlLevel()) },
                path: { [weak store] in store?.projectPath($0) },
                home: { [weak store] id in store.flatMap { store in store.projectID(ofSession: id).flatMap(store.projectPath) } },
                lastBlock: { [weak swarm] tab in
                    guard let url = swarm?.transcriptURL(tab) else { return nil }
                    return await Task.detached(priority: .utility) { SwarmService.lastBlock(in: url)?.text }.value
                }),
            git: git, gates: GateRunner(root: tests), locks: store.lockService, checkout: CheckoutGit(), worktrees: LaneWorktree(),
            store: LandingStore(root: root), clock: swarm.clock, now: now)

        let spawner = swarm.launcher
        let integrator = LandingAgent(root: root, inputs: .init(
            open: { [weak store] project, launch, folder in await store?.openIntegrator(project: project, launch, folder: folder) },
            deliver: { [weak spawner] session, text in
                if case .success? = await spawner?.deliver(text, to: session) { return true }
                return false
            },
            exists: { [weak store] in store?.isInLandingFolder($0) ?? false },
            ended: { [weak store] in store?.agentProcessEnded($0) ?? false },
            status: { [weak store] in store?.status(for: $0) },
            tell: { [weak swarm] in await swarm?.host?.tellAgent($0, $1) ?? false },
            tabs: { [weak store] folder in
                let folder = SessionStore.comparablePath(folder)
                return (store?.repos.flatMap(\.sessions) ?? []).filter {
                    SessionStore.isInLandingFolder($0) && SessionStore.comparablePath(LaneNames.landing(checkout: $0.workingDirectory)) == folder
                }.map(\.id)
            },
            name: { [weak store] in store?.session(for: $0)?.title },
            isAtWork: { [weak store] in store?.isAgentWorking($0) ?? false },
            lastActive: { [weak store] in store?.lastActiveAt(for: $0) },
            close: { [weak store] in store?.closeSession($0) },
            route: { [weak routing] project in routing.flatMap { Self.route($0, project: project) } },
            codexHasFullAccess: { [weak preferences] project in
                guard case .codex(let options)? = preferences?.resolvedOptions(for: .codex, project: project) else { return false }
                return options.sandbox == "danger-full-access"
            },
            readable: { _ in [tests.path] },
            run: { [weak service] in service?.run($0) },
            sides: { [weak store, weak swarm] run, files in
                guard let store, let swarm else { return (.init(), .init()) }
                return await LandingSides(git: git, closed: visibility.closed(project: run.project), backend: swarm.backend)
                    .sides(of: run, files: files, plan: { await store.plan(of: $0) }, owners: service.inputs.owners(run.project))
            },
            tasks: { [weak swarm] run in
                guard let swarm else { return [] }
                return await LandingSides(git: git, closed: visibility.closed(project: run.project), backend: swarm.backend).tasks(of: run)
            }), now: now)
        service.helper = integrator
        self.service = service
        self.integrator = integrator
    }

    /// Settings, "Agents in tabs may manage Flight Control": whether this caller may change the landings of a
    /// project. Read-only was refused at the socket.
    static func mayManage(_ caller: ControlCaller, _ project: String, in store: SessionStore?, level: FlightControlScopeLevel) -> Bool {
        guard case .session(let tab) = caller, level == .ownProject else { return true }
        return store.flatMap { store in store.projectID(ofSession: tab).flatMap(store.projectPath) }.map(SwarmService.key) == SwarmService.key(project)
    }

    /// What the project's rules say for the kind `integrate`, if it has that kind and a rule for it. A model
    /// that the index would rank, or a default, is no choice of anybody.
    static func route(_ routing: RoutingService, project: String) -> ModelRef? {
        let url = URL(fileURLWithPath: project, isDirectory: true)
        guard let kinds = try? routing.kindStore.kinds(project: url), let kind = KindResolution.resolve("integrate", in: kinds) else { return nil }
        let block = routing.makeRouter().assign(kind: kind, project: url, catalogs: routing.lastCatalogs, now: Date())
        return !block.isUnroutable && block.block.source.by == .rule ? block.block.modelRef : nil
    }
}

/// Whose work a landing brings, for the questions to the Integrator. What cannot be found out is left out:
/// the prompt then sends it to the commits.
struct LandingSides {
    let git: LandingGit
    let closed: [LaneVisibility.Closed]
    let backend: any SwarmBackend
    /// Commits and tasks looked at for one question.
    private static let mostCommits = 20, mostTasks = 20

    /// The tasks on each side whose work touched these files, and the plans they come from.
    @MainActor
    func sides(of run: LandingRun, files: [String], plan: (UUID) async -> String?, owners: [String: UUID]) async -> (main: LandingPrompt.Side, branch: LandingPrompt.Side) {
        guard let source = run.source, let main = run.mainTip else { return (.init(), .init()) }
        func side(_ from: String, _ to: String, _ closed: [LaneVisibility.Closed]) async -> LandingPrompt.Side {
            var left = await git.commits(from: from, to: to, touching: files, most: Self.mostCommits, in: run.project) ?? []
            // Git is asked only about the closes of this stretch, and once for each: they are kept for weeks.
            let here = left.isEmpty ? [] : await git.commits(from: from, to: to, in: run.project) ?? []
            var tasks: [String] = []
            for close in closed where !left.isEmpty && here.contains(close.commit) {
                // A task's commits end with the one it was closed at, so the first close that has one of these.
                let its = await git.commits(from: from, to: close.commit, in: run.project) ?? []
                if left.contains(where: its.contains), !tasks.contains(close.task) { tasks.append(close.task) }
                left.removeAll(where: its.contains)
            }
            var path: String?
            if let intake = tasks.lazy.compactMap({ owners[$0] }).first { path = await plan(intake) }
            return .init(tasks: await details(tasks, run), plan: path)
        }
        return (await side(source, main, closed.filter { $0.lane != run.branch }), await side(main, source, closed.filter { $0.lane == run.branch }))
    }

    /// The tasks closed on the branch whose code main does not have yet.
    @MainActor
    func tasks(of run: LandingRun) async -> [TaskDetail] {
        var tasks: [String] = []
        guard let main = run.mainTip, let source = run.source, let here = await git.commits(from: main, to: source, in: run.project) else { return [] }
        for close in closed.reversed() where close.lane == run.branch && here.contains(close.commit) && tasks.count < Self.mostTasks {
            tasks.append(close.task)
        }
        return await details(tasks.reversed(), run)
    }

    @MainActor
    private func details(_ tasks: [String], _ run: LandingRun) async -> [TaskDetail] {
        var details: [TaskDetail] = []
        for task in tasks {
            if let detail = await backend.taskDetail(task, project: URL(fileURLWithPath: run.project, isDirectory: true)) { details.append(detail) }
        }
        return details
    }
}

extension SessionStore {
    /// The Integrator's tab: in the project, with its agent in the landing folder. Not a swarm's agent, so it
    /// takes no file locks and its commits ask nobody.
    func openIntegrator(project: String, _ launch: LandingAgent.Launch, folder: String) async -> UUID? {
        var overrides = launch.overrides
        if !launch.readable.isEmpty { overrides.readable = launch.readable }
        let made = await createSession(agent: launch.agent, in: project, selecting: false, overrides: overrides, transcriptDirectory: folder)
        guard case .success(let id) = made, sessionExists(id) else { return nil }
        rename(id, to: "Integrator")
        return id
    }

    /// Whether the tab is open and its agent works in its project's landing folder. One that was restored while
    /// that folder was gone is in the main checkout, and must settle no merge there.
    func isInLandingFolder(_ id: UUID) -> Bool { session(for: id).map(Self.isInLandingFolder) ?? false }

    static func isInLandingFolder(_ session: Session) -> Bool {
        let folder = comparablePath(LaneNames.landing(checkout: session.workingDirectory)), at = comparablePath(session.transcriptDirectory)
        return at == folder || at.hasPrefix(folder + "/")
    }

    /// The file that an intake's plan was released to, from the top of the checkout.
    func plan(of id: UUID) async -> String? {
        guard let intake = intakeService.intake(id) else { return nil }
        let repo = URL(fileURLWithPath: intake.projectPath, isDirectory: true), title = IntakeTitle(intent: intake.intent).title
        return await Task.detached { () -> String? in
            let slug = PlanExporter.resolveSlug(title: title, intakeID: id.uuidString) { RepoCommitter.owner(of: $0, repo: repo) }
            let path = "docs/plans/\(slug)/plan.md"
            return FileManager.default.fileExists(atPath: repo.appendingPathComponent(path).path) ? path : nil
        }.value
    }
}
