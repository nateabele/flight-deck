import Foundation
import HostKit

enum CloudSetupError: Error, Equatable, CustomStringConvertible {
    /// The OAuth client is recorded against this Mac's tailnet, so one must be running.
    case tailscaleNotRunning

    var description: String {
        switch self {
        case .tailscaleNotRunning: "Tailscale isn't running on this Mac, so there is no tailnet to save the client for."
        }
    }
}

/// Settings → Cloud → Set up… (spec §9): a checklist whose items turn green as the live checks
/// `infra doctor` makes pass, each with its automation. Every step can be skipped — Tailscale
/// entirely (public mode), either cloud, or the test.
///
/// Tailscale is one step. Connect opens Tailscale's API access token page and watches the
/// clipboard; once a `tskey-api-…` token is copied, the rest is automatic: Flight Deck's rules
/// go into the policy, an OAuth client scoped to cloud machines is created and saved in the
/// Keychain, and the token is revoked and cleared off the clipboard.
///
/// Logic only; `CloudSetupSheet` draws it. Every outside effect — opening a URL, the clipboard,
/// a delegated run — is a closure the app supplies and a test spies on.
@MainActor
final class CloudSetupModel: ObservableObject {
    enum StepID: String, CaseIterable { case tools, aws, gcp, quota, tailscale, budget, test }

    /// Where the Tailscale step is between checks: idle, watching the clipboard for a token,
    /// spending one (`connectRun` says how far it got), or waiting on something else (the
    /// words shown under the spinner).
    enum TailscalePhase: Equatable { case idle, watching, connecting, working(String) }

    /// One Connect, from the token being taken until the user closes it: each thing the token
    /// pays for, ticked off as it happens, so its revocation reads as the last step done and
    /// not as something gone wrong.
    struct ConnectRun: Equatable {
        enum Outcome: Equatable { case running, succeeded, stopped }
        var items: [ConnectItem]
        var outcome: Outcome = .running
    }

    struct ConnectItem: Equatable, Identifiable {
        enum ID: String { case token, tailnet, policy, client, oldClient, revoke }
        enum State: Equatable { case pending, running, done, skipped, failed }
        let id: ID
        let title: String
        var state: State = .pending
        var note: String?
    }

    struct Step: Equatable {
        let id: StepID
        var state: State
        var detail: String
        /// The automation's button title, nil when there is nothing to press.
        var action: String?
        var skipped: Bool
        enum State: Equatable { case pending, running, ok, failed }
    }

    /// Runs `command` on the host named `host`, from `cwd`, and returns its output.
    typealias HostRun = @MainActor (_ host: String, _ command: [String], _ cwd: URL) async throws -> String

    static let keysPage = URL(string: "https://login.tailscale.com/admin/settings/keys")!
    static let policyEditor = URL(string: "https://login.tailscale.com/admin/acls/file")!
    static let tailscaleApp = URL(fileURLWithPath: "/Applications/Tailscale.app")
    /// Who may assign `tag:flightdeck-cloud`: the tailnet's admins, whose OAuth client mints the keys.
    static let tagOwner = "autogroup:admin"
    /// The OAuth client's name on Tailscale's Trust credentials page (50 characters at most).
    static let clientDescription = "Flight Deck cloud machines"
    static let testMachineName = "fd-setup-test"
    /// The cheapest machine of each preset that the default allowlist admits.
    static let cheapestType = ["aws": "t4g.nano", "gcp": "e2-micro"]

    static let connectAction = "Connect Tailscale"
    static let connectPitch = "Connect opens Tailscale's API access token page. Generate a token and copy it: Flight Deck then adds its tag to the policy, creates an OAuth client for cloud machines, and revokes the token."
    /// Seconds the clipboard is watched for a token before Connect gives up.
    static let watchLimit: TimeInterval = 600

    static let testPitch = "Creates the cheapest machine for at most 15 minutes, runs uname -a on it, destroys it, and shows the time and cost (about a cent)."

    static let enableComputeAction = "Enable Compute Engine API"

    @Published private(set) var steps: [Step]
    /// The Tools step's download, 0...1, while one runs; nil otherwise.
    @Published private(set) var toolProgress: Double?
    @Published private(set) var tailscalePhase: TailscalePhase = .idle
    /// The last Connect's checklist, kept after it finishes until `closeConnectRun()`.
    @Published private(set) var connectRun: ConnectRun?
    /// The policy change as the sheet previews it: the rules Flight Deck adds, until a token
    /// reads the real policy and this becomes its exact diff. Nil when there is nothing to show
    /// (Tailscale not running, or the policy already had the rules).
    @Published private(set) var policyDiff: String?
    /// True once `policyDiff` is the change Connect actually wrote.
    @Published private(set) var policyDiffApplied = false

    /// Flight Deck's rules diffed into an empty policy: the preview shown before any token.
    static let plannedPolicyDiff: String = HuJSONPatcher.addFlightDeckRules(
        to: "{\n}\n", tag: TailnetIntegration.cloudTag, ownerAutogroup: tagOwner)?.diff ?? ""

    private let service: InfraService
    private let tailnet: TailnetIntegration
    private let accounts: [String: CloudAccount]
    private let open: (URL) -> Void
    private let clipboard: () -> String?
    private let copy: (String) -> Void
    private let clearClipboard: (String) -> Void
    private let resolver: ToolResolver?
    private let budget: () -> BudgetSettings
    private let regions: () -> [String: String]
    private let run: HostRun
    private let workRoot: URL
    private let testRunTimeout: TimeInterval
    private let pollInterval: TimeInterval

    private var userSkipped: Set<StepID> = []
    private var localTailnet: String?
    private var watchTask: Task<Void, Never>?
    /// The token kept after the policy could not be patched, so Continue can finish once the
    /// user has pasted the rules in by hand. Never stored anywhere else.
    private var heldToken: String?
    /// Tokens already tried: one left on the clipboard is not taken a second time.
    private var usedTokens: Set<String> = []
    /// Why the last Connect could not revoke its token, shown once the step is green.
    private var revokeNote: String?

    init(service: InfraService, tailnet: TailnetIntegration, accounts: [String: CloudAccount],
         open: @escaping (URL) -> Void, clipboard: @escaping () -> String?,
         copy: @escaping (String) -> Void = { _ in }, clearClipboard: @escaping (String) -> Void = { _ in },
         resolver: ToolResolver? = nil,
         budget: @escaping () -> BudgetSettings = { .default },
         regions: @escaping () -> [String: String] = { CloudPreferences().regions },
         run: @escaping HostRun = { _, _, _ in throw InfraLiveError.noDelegation },
         workRoot: URL = FileManager.default.temporaryDirectory.appendingPathComponent("flightdeck-setup-test"),
         testRunTimeout: TimeInterval = 180, pollInterval: TimeInterval = 0.5) {
        self.service = service
        self.tailnet = tailnet
        self.accounts = accounts
        self.open = open
        self.clipboard = clipboard
        self.copy = copy
        self.clearClipboard = clearClipboard
        self.resolver = resolver
        self.budget = budget
        self.regions = regions
        self.run = run
        self.workRoot = workRoot
        self.testRunTimeout = testRunTimeout
        self.pollInterval = pollInterval
        steps = StepID.allCases.map { Step(id: $0, state: .pending, detail: "", action: nil, skipped: false) }
        // The one step no check fills in: it runs only when asked, because it costs money.
        set(.test, .pending, Self.testPitch, action: "Run Test")
    }

    static func title(_ id: StepID) -> String {
        switch id {
        case .tools: "Tools"
        case .aws: "AWS sign-in"
        case .gcp: "GCP sign-in"
        case .quota: "Quota"
        case .tailscale: "Tailscale"
        case .budget: "Budget"
        case .test: "Test machine"
        }
    }

    func step(_ id: StepID) -> Step { steps.first { $0.id == id }! }

    // MARK: - Checks

    /// Re-runs every check. The test step keeps its last result: it costs money to repeat.
    func refresh() async {
        await refreshTools()
        await refreshAccount("aws")
        await refreshAccount("gcp")
        await runQuota(openWhenLow: false)
        await refreshTailnet()
        refreshBudget()
    }

    private func refreshTools() async {
        guard let resolver else { return set(.tools, .pending, "Not checked.") }
        var tools: [InfraTool] = [.tofu]
        if !isSkipped(.aws) { tools.append(.aws) }
        if !isSkipped(.gcp) { tools.append(.gcloud) }
        var found: [String] = [], missing: [String] = []
        for tool in tools {
            do {
                let resolved = try await resolver.resolve(tool, provision: false)
                found.append("\(tool.rawValue) \(resolved.version)")
            } catch {
                missing.append(Self.describe(error))
            }
        }
        if missing.isEmpty { return set(.tools, .ok, found.joined(separator: " · ")) }
        let downloadable = missing.contains { $0.contains("can download") }
        set(.tools, .failed, missing.joined(separator: "\n"), action: downloadable ? "Download" : nil)
    }

    private func refreshAccount(_ cloud: String) async {
        let id: StepID = cloud == "aws" ? .aws : .gcp
        guard !isSkipped(id) else { return apply() }
        guard let account = accounts[cloud] else { return set(id, .failed, "No \(cloud) account is configured.") }
        switch await account.status() {
        case .ready(let identity):
            // GCP creates nothing until the Compute Engine API is on; enabling is idempotent,
            // so the action is offered rather than checked (a check is a second slow call).
            set(id, .ok, "Signed in: \(identity)",
                // Keyed on the step's own cloud: every live account conforms, and on the AWS
                // step this button would run `perform(.aws)`, a sign-in.
                action: id == .gcp && account is ComputeAPIEnabling ? Self.enableComputeAction : nil)
        case .signedOut(let fix): set(id, .failed, "Signed out. `\(fix)` signs in.", action: "Sign in")
        case .unavailable(let why): set(id, .failed, why)
        }
    }

    /// The cheapest preset machine's quota in each cloud not skipped; `openWhenLow` opens the
    /// increase page of the first that is too low.
    private func runQuota(openWhenLow: Bool) async {
        let clouds = ["aws", "gcp"].filter { !isSkipped($0 == "aws" ? .aws : .gcp) && accounts[$0] != nil }
        guard !clouds.isEmpty else { return set(.quota, .pending, "No cloud to check.") }
        set(.quota, .running, "Checking…")
        var lines: [String] = [], low: [URL] = [], failed = false
        for cloud in clouds {
            let type = Self.cheapestType[cloud]!, region = regions()[cloud] ?? ""
            do {
                let q = try await accounts[cloud]!.quota(region: region, instanceType: type)
                lines.append("\(cloud) \(type) in \(region): \(Self.number(q.have)) available, \(Self.number(q.need)) needed")
                if !q.ok {
                    failed = true
                    if let url = q.increaseURL { low.append(url) }
                }
            } catch {
                failed = true
                lines.append("\(cloud): \(Self.describe(error))")
            }
        }
        set(.quota, failed ? .failed : .ok, lines.joined(separator: "\n"), action: low.isEmpty ? nil : "Request increase")
        if openWhenLow, let url = low.first { open(url) }
    }

    /// The Tailscale step from what this Mac's `tailscale` and the Keychain say. Left alone
    /// while Connect is watching or working: Check Again must not cut it off mid-way.
    private func refreshTailnet() async {
        guard tailscalePhase == .idle else { return }
        await settleTailnetStep()
    }

    /// The step's resting state, with no phase check: Connect and Open Tailscale call it before
    /// they go idle, so the row never shows a spinner-less "running" in between.
    private func settleTailnetStep() async {
        let local = await tailnet.local()
        guard local.running, let name = local.tailnet else {
            localTailnet = nil
            policyDiff = nil
            return set(.tailscale, .pending,
                       "Tailscale isn't running on this Mac, so cloud machines use public mode. Open Tailscale to use tailnet mode.",
                       action: "Open Tailscale")
        }
        localTailnet = name
        // A token held after a hand-edited policy finishes the same Connect rather than starting one.
        let held = heldToken == nil ? nil : "Continue"
        switch await tailnet.mode() {
        case .available(let client):
            var lines = ["This Mac is on \(name), and OAuth client \(client.id) is in the Keychain.", Self.lockLine(local)]
            if let revokeNote { lines.append(revokeNote) }
            // Reconnect replaces the client, e.g. one made by hand with broader scopes than it needs.
            if !policyDiffApplied { policyDiff = nil }
            set(.tailscale, .ok, lines.joined(separator: "\n"), action: held ?? "Reconnect")
        case .mismatch(let local, let other):
            if !policyDiffApplied, policyDiff == nil { policyDiff = Self.plannedPolicyDiff }
            set(.tailscale, .failed, "This Mac is on \(local), but the saved OAuth client is for \(other). Connect makes one for \(local).",
                action: held ?? Self.connectAction)
        case .notConfigured, .notRunning:
            // Not a failure: nothing is wrong yet, there is only something to do.
            if !policyDiffApplied, policyDiff == nil { policyDiff = Self.plannedPolicyDiff }
            set(.tailscale, .pending, "This Mac is on \(name). " + Self.connectPitch, action: held ?? Self.connectAction)
        }
    }

    /// Tailnet Lock is a note, not a step: it changes who signs new machines, not whether setup is done.
    private static func lockLine(_ local: LocalTailnet) -> String {
        if !local.lockEnabled { return "Tailnet Lock is off." }
        if local.lockSigner { return "Tailnet Lock is on, and this Mac signs each new machine." }
        return "Tailnet Lock is on and this Mac isn't a signer: sign each new machine with `tailscale lock sign` on a signing device."
    }

    private func refreshBudget() {
        let b = budget(), usd = InfraPreflight.usd
        let parts = [
            b.monthlyCapUSD.map { "Monthly \(usd($0))" } ?? "No monthly cap",
            b.perMachineCapUSD.map { "per machine \(usd($0))" } ?? "no per-machine cap",
            "warn at \(Int((b.warnFraction * 100).rounded()))%",
            "\(b.maxConcurrent) at once, TTL ≤ \(b.maxTTL.formatted), idle ≤ \(b.maxIdle.formatted)",
        ]
        set(.budget, .ok, parts.joined(separator: " · "))
    }

    // MARK: - Automations

    func perform(_ id: StepID) async {
        switch id {
        case .tools:
            for tool in [InfraTool.tofu, .aws, .gcloud] {
                if tool == .aws && isSkipped(.aws) || tool == .gcloud && isSkipped(.gcp) { continue }
                set(.tools, .running, "Getting \(tool.rawValue)…")
                await provision(tool)
            }
            await refreshTools()
        case .gcp where step(.gcp).state == .ok:
            await enableCompute()
        case .aws, .gcp:
            let cloud = id == .aws ? "aws" : "gcp"
            guard let account = accounts[cloud] else { return await refreshAccount(cloud) }
            set(id, .running, "Finish signing in in the browser…")
            do { try await account.signIn() } catch {
                return set(id, .failed, Self.describe(error), action: "Sign in")
            }
            await refreshAccount(cloud)
        case .quota:
            await runQuota(openWhenLow: true)
        case .tailscale:
            if let heldToken { return await connect(token: heldToken) }
            if localTailnet == nil {
                await openTailscale()
            } else {
                startWatching()
            }
        case .budget:
            refreshBudget()
        case .test:
            await runTest()
        }
    }

    /// One tool through `InfraService` (one download per tool, however many ask), its progress
    /// published as it arrives. Every value is delivered before this returns, so a late one
    /// can never re-show a bar for a step that has finished.
    private func provision(_ tool: InfraTool) async {
        let (stream, continuation) = AsyncStream.makeStream(of: Double.self)
        let forward = Task { @MainActor in
            for await p in stream { self.toolProgress = p }
        }
        // A failure is reported by the check that follows, in the resolver's own words.
        _ = try? await service.tool(tool) { continuation.yield($0) }
        continuation.finish()
        await forward.value
        toolProgress = nil
    }

    private func enableCompute() async {
        guard let account = accounts["gcp"] as? ComputeAPIEnabling else { return }
        let signedIn = step(.gcp).detail
        set(.gcp, .running, "Enabling the Compute Engine API…")
        do {
            switch try await account.enableComputeAPI() {
            case .enabled:
                set(.gcp, .ok, "\(signedIn)\nThe Compute Engine API is enabled.")
            case .needsConsole(let page):
                open(page)
                set(.gcp, .failed, "\(signedIn)\nThis account can't enable the Compute Engine API: enable it on the page that opened, or ask a project owner.",
                    action: Self.enableComputeAction)
            }
        } catch {
            set(.gcp, .failed, "\(signedIn)\n\(Self.describe(error))", action: Self.enableComputeAction)
        }
    }

    func skip(_ id: StepID) {
        if id == .tailscale { stopWatching() }
        userSkipped.insert(id)
        apply()
    }

    func unskip(_ id: StepID) {
        userSkipped.remove(id)
        apply()
    }

    // MARK: - Tailscale

    /// Opens the Tailscale app and waits up to a minute for it to come up, so the step moves
    /// on to Connect without a Check Again.
    private func openTailscale() async {
        open(Self.tailscaleApp)
        tailscalePhase = .working("Waiting for Tailscale to connect…")
        set(.tailscale, .running, "")
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline, !Task.isCancelled {
            if await tailnet.local().running { break }
            try? await Task.sleep(nanoseconds: UInt64(max(pollInterval, 0.01) * 2e9))
        }
        await settleTailnetStep()
        tailscalePhase = .idle
    }

    /// Opens the API access token page and watches the clipboard until a token appears there,
    /// the watch is stopped, or `watchLimit` passes. Only a `tskey-api-…` value is ever taken.
    func startWatching(limit: TimeInterval = CloudSetupModel.watchLimit) {
        watchTask?.cancel()
        connectRun = nil
        open(Self.keysPage)
        // A Reconnect previews the rules again rather than showing the last change as made.
        policyDiffApplied = false
        policyDiff = Self.plannedPolicyDiff
        tailscalePhase = .watching
        set(.tailscale, .running, "")
        let poll = UInt64(max(pollInterval, 0.01) * 1e9)
        watchTask = Task { [weak self] in
            let deadline = Date().addingTimeInterval(limit)
            while !Task.isCancelled, Date() < deadline {
                guard let self else { return }
                if let text = self.clipboard(), let token = Self.parseAPIToken(text)?.token,
                   !self.usedTokens.contains(token) {
                    self.watchTask = nil
                    await self.connect(token: token)
                    return
                }
                try? await Task.sleep(nanoseconds: poll)
            }
            guard let self, !Task.isCancelled else { return }
            self.watchTask = nil
            self.tailscalePhase = .idle
            self.set(.tailscale, .failed, "Stopped watching the clipboard after \(Int(limit / 60)) minutes without a token.",
                     action: Self.connectAction)
        }
    }

    /// Stops a clipboard watch, e.g. when the sheet closes. A Connect already working goes on.
    func stopWatching() {
        watchTask?.cancel()
        watchTask = nil
        guard tailscalePhase == .watching else { return }
        tailscalePhase = .idle
        set(.tailscale, .pending, "Stopped watching the clipboard. " + Self.connectPitch, action: Self.connectAction)
    }

    /// The checklist's Close button: a finished Connect's list goes away only when asked.
    func closeConnectRun() {
        guard connectRun?.outcome != .running else { return }
        connectRun = nil
    }

    /// Marks one checklist item; the run's other items are untouched.
    private func tick(_ id: ConnectItem.ID, _ state: ConnectItem.State, _ note: String? = nil) {
        guard let i = connectRun?.items.firstIndex(where: { $0.id == id }) else { return }
        connectRun?.items[i].state = state
        connectRun?.items[i].note = note
    }

    /// Everything one API access token pays for: Flight Deck's rules into the policy (only
    /// over the policy they were diffed against), an OAuth client scoped to cloud machines
    /// into the Keychain, the client it replaces deleted, and the token itself revoked.
    func connect(token: String) async {
        usedTokens.insert(token)
        clearClipboard(token)
        revokeNote = nil
        let tokenID = Self.parseAPIToken(token)?.id
        let previous = await currentClientID()
        var items = [
            ConnectItem(id: .token, title: "Take the token off the clipboard", state: .done,
                        note: "Cleared from the clipboard, so it isn't pasted anywhere by mistake."),
            ConnectItem(id: .tailnet, title: "Check this Mac's tailnet"),
            ConnectItem(id: .policy, title: "Add Flight Deck's tag to the policy"),
            ConnectItem(id: .client, title: "Create an OAuth client for cloud machines"),
        ]
        if previous != nil { items.append(ConnectItem(id: .oldClient, title: "Remove the OAuth client this one replaces")) }
        items.append(ConnectItem(id: .revoke, title: "Revoke the token"))
        connectRun = ConnectRun(items: items)
        tailscalePhase = .connecting
        set(.tailscale, .running, "")

        // The item that was running fails with the reason; the ones after it stay undone.
        func fail(_ item: ConnectItem.ID, _ why: String, action: String = Self.connectAction) {
            tick(item, .failed, why)
            connectRun?.outcome = .stopped
            tailscalePhase = .idle
            set(.tailscale, .failed, why, action: action)
        }

        tick(.tailnet, .running)
        let local = await tailnet.local()
        guard local.running, let name = local.tailnet else {
            heldToken = nil
            return fail(.tailnet, CloudSetupError.tailscaleNotRunning.description, action: "Open Tailscale")
        }
        localTailnet = name
        tick(.tailnet, .done, "This Mac is on \(name).")

        // The policy: read, patch, write against its ETag; one fresh try if someone edited it meanwhile.
        tick(.policy, .running)
        var applied: String?
        policyDiffApplied = false
        for attempt in 1...2 {
            let fetched: (hujson: String, etag: String)
            do { fetched = try await tailnet.fetchPolicy(token: token) } catch {
                heldToken = nil
                return fail(.policy, "Couldn't read the policy with that token (\(Self.describe(error))). Connect again and copy a fresh token.")
            }
            guard let patch = HuJSONPatcher.addFlightDeckRules(to: fetched.hujson, tag: TailnetIntegration.cloudTag,
                                                               ownerAutogroup: Self.tagOwner) else {
                // Held, not dropped: once the rules are in by hand, Continue finishes with it.
                heldToken = token
                copy(HuJSONPatcher.snippet(tag: TailnetIntegration.cloudTag, ownerAutogroup: Self.tagOwner))
                open(Self.policyEditor)
                return fail(.policy, "Flight Deck couldn't place its rules in this policy safely, so they are on the clipboard: paste them into the policy editor that opened, save it, then choose Continue.",
                            action: "Continue")
            }
            // The preview becomes the exact change, shown while it is written.
            policyDiff = patch.diff.isEmpty ? nil : patch.diff
            if patch.diff.isEmpty { break }
            do {
                try await tailnet.savePolicy(token: token, hujson: patch.patched, etag: fetched.etag)
                applied = patch.diff
                break
            } catch TailnetError.policyChanged where attempt == 1 {
                continue
            } catch {
                heldToken = nil
                return fail(.policy, "Couldn't update the policy (\(Self.describe(error))).")
            }
        }
        heldToken = nil
        policyDiff = applied
        policyDiffApplied = applied != nil
        tick(.policy, .done, applied == nil ? "It already had Flight Deck's rules, so nothing changed."
                                            : "Added. The change is under \"Policy change Flight Deck made\".")

        tick(.client, .running)
        let client: (id: String, secret: String)
        do {
            client = try await tailnet.createOAuthClient(token: token, tag: TailnetIntegration.cloudTag,
                                                         scopes: TailnetIntegration.cloudClientScopes,
                                                         description: Self.clientDescription)
            try tailnet.saveClient(TailscaleOAuthClient(id: client.id, secret: client.secret, tailnet: name))
        } catch {
            return fail(.client, "Couldn't create the OAuth client (\(Self.describe(error))). Connect again to retry.")
        }
        tick(.client, .done, "\(client.id), saved in the Keychain. Cloud machines join the tailnet with it.")

        var leftovers: [String] = []
        // The client replaced is deleted only when Flight Deck made it (its description says
        // so): one made by hand on the admin page may serve something else too.
        if let previous {
            tick(.oldClient, .running)
            if previous == client.id {
                tick(.oldClient, .skipped, "Tailscale returned the same client, so there is nothing to remove.")
            } else if (try? await tailnet.keyDescription(token: token, id: previous)) == Self.clientDescription {
                do {
                    try await tailnet.revokeKey(token: token, id: previous)
                    tick(.oldClient, .done, "Deleted \(previous).")
                } catch {
                    tick(.oldClient, .failed, "Couldn't delete \(previous) (\(Self.describe(error))). Delete it on Tailscale's Trust credentials page.")
                    leftovers.append("the old OAuth client \(previous) could not be deleted (\(Self.describe(error)))")
                }
            } else {
                tick(.oldClient, .skipped, "\(previous) was made by hand, so it was left in place. Delete it on Tailscale's Trust credentials page if nothing else uses it.")
                leftovers.append("the old OAuth client \(previous) was made by hand, so it was left in place")
            }
        }

        tick(.revoke, .running)
        if let tokenID {
            do {
                try await tailnet.revokeKey(token: token, id: tokenID)
                tick(.revoke, .done, "Tailscale now lists it under Invalidated. That is expected: it was good for this one Connect only.")
            } catch {
                tick(.revoke, .failed, "Couldn't revoke it (\(Self.describe(error))). Revoke it on Tailscale's Keys page.")
                leftovers.append("the API access token could not be revoked (\(Self.describe(error)))")
            }
        } else {
            tick(.revoke, .failed, "Its ID couldn't be read from it. Revoke it on Tailscale's Keys page.")
            leftovers.append("the API access token could not be revoked (its ID couldn't be read)")
        }
        if !leftovers.isEmpty {
            revokeNote = "Done, but " + leftovers.joined(separator: ", and ")
                + ". Tailscale's Keys and Trust credentials pages list what is left."
        }
        connectRun?.outcome = .succeeded
        await settleTailnetStep()
        tailscalePhase = .idle
    }

    /// The saved client's ID when it is for the tailnet this Mac is on: Reconnect replaces it.
    private func currentClientID() async -> String? {
        if case .available(let c) = await tailnet.mode() { return c.id }
        return nil
    }

    /// The API access token in `text` and its key ID: Tailscale's tokens read
    /// `tskey-api-<id>-<secret>`, and the ID is what revoking one takes.
    static func parseAPIToken(_ text: String) -> (token: String, id: String)? {
        guard let range = text.range(of: #"tskey-api-k[A-Za-z0-9]+-[A-Za-z0-9]+"#, options: .regularExpression)
        else { return nil }
        let token = String(text[range])
        guard let id = token.dropFirst("tskey-api-".count).split(separator: "-").first.map(String.init) else { return nil }
        return (token, id)
    }

    // MARK: - Test machine

    /// The cheapest preset machine of the first signed-in cloud, a 15-minute TTL, `uname -a`
    /// run on it as a delegated run, then destroyed — whatever happened in between — with the
    /// time and cost reported.
    func runTest() async {
        set(.test, .running, "Choosing a cloud…")
        var chosen: String?
        for cloud in ["aws", "gcp"] where !isSkipped(cloud == "aws" ? .aws : .gcp) {
            if let account = accounts[cloud], case .ready = await account.status() { chosen = cloud; break }
        }
        guard let cloud = chosen else {
            return set(.test, .failed, "Sign in to AWS or GCP first, or skip this step.", action: "Run Test")
        }
        let name = Self.testMachineName, type = Self.cheapestType[cloud]!
        let config = InfraConfig(source: .preset("\(cloud)-linux"), region: regions()[cloud], instanceType: type,
                                 ttl: HostKit.Duration(seconds: 900), idle: HostKit.Duration(seconds: 900))
        let started = Date()
        var output: String?, failure: String?
        do {
            _ = try await service.up(name: name, config: config, repoRoot: workRoot, owner: .setupTest) { [weak self] event in
                if case .progress(let line) = event { self?.set(.test, .running, line) }
            }
            set(.test, .running, "Running uname -a on \(name)…")
            output = try await runWithTimeout(name)
        } catch {
            failure = Self.describe(error)
        }
        // Only a machine this step created (same name, same scratch repo) is destroyed here.
        if let m = service.registry.machine(named: name), m.repoRoot == workRoot.standardizedFileURL.path {
            set(.test, .running, "Destroying \(name)…")
            do { try await service.down(name: name) { _ in } } catch {
                failure = (failure.map { $0 + "; and " } ?? "")
                    + "\(name) could not be destroyed (\(Self.describe(error))): run `flightdeck infra down \(name)`"
            }
        }
        let cost = InfraPreflight.usd(service.ledger.spent(name: name, now: service.now))
        let took = Self.elapsed(Date().timeIntervalSince(started))
        if let failure {
            set(.test, .failed, failure, action: "Run Test")
        } else {
            let first = output?.split(separator: "\n").first.map(String.init) ?? ""
            set(.test, .ok, "\(first)\n\(cloud) \(type) · \(took) · ~\(cost) est.", action: "Run Test")
        }
    }

    struct TestRunTimedOut: Error {}

    /// The delegated `uname -a`, abandoned after `testRunTimeout`: a run that never ends must
    /// not hold the test machine (and its bill) for the rest of its TTL. The run is cancelled,
    /// so the delegated run's own cancellation stops it.
    private func runWithTimeout(_ name: String) async throws -> String {
        let run = run, workRoot = workRoot, timeout = testRunTimeout
        do {
            return try await withThrowingTaskGroup(of: String.self) { group in
                group.addTask { @MainActor in try await run(name, ["uname", "-a"], workRoot) }
                group.addTask {
                    try await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000))
                    throw TestRunTimedOut()
                }
                defer { group.cancelAll() }
                return try await group.next()!
            }
        } catch is TestRunTimedOut {
            throw InfraError.refused("uname -a on \(name) did not finish within \(Int(timeout.rounded(.up))) s")
        }
    }

    // MARK: - Plumbing

    private func isSkipped(_ id: StepID) -> Bool { userSkipped.contains(id) }

    private func set(_ id: StepID, _ state: Step.State, _ detail: String, action: String? = nil) {
        guard let i = steps.firstIndex(where: { $0.id == id }) else { return }
        steps[i] = Step(id: id, state: state, detail: detail, action: action, skipped: isSkipped(id))
    }

    /// Re-stamps every step's `skipped` after a skip or unskip.
    private func apply() {
        steps = steps.map { var s = $0; s.skipped = isSkipped(s.id); return s }
    }

    private static func number(_ x: Double) -> String { x == x.rounded() ? String(Int(x)) : String(x) }

    private static func elapsed(_ t: TimeInterval) -> String {
        let s = max(0, Int(t))
        return s >= 60 ? "\(s / 60)m \(s % 60)s" : "\(s)s"
    }

    /// An error in words the user can act on, not Swift's enum spelling.
    nonisolated static func describe(_ error: Error) -> String {
        switch error {
        case ToolError.missing(_, let why): why
        case ToolError.checksumMismatch(let tool): "the \(tool.rawValue) download did not match its pinned checksum"
        case ToolError.downloadFailed(let tool, let why): "\(tool.rawValue) download failed: \(why)"
        case CloudAccountError.failed(let why): why
        case CloudAccountError.unsupportedInstanceType(let type): "no quota is known for \(type)"
        case let e as HTTPStatusError: "HTTP \(e.status)"
        case InfraError.preflight(let checks):
            checks.filter { !$0.ok }.map { "\($0.detail)\($0.fix.map { " \($0)" } ?? "")" }.joined(separator: "\n")
        case InfraError.refused(let why), InfraError.nameInUse(let why): why
        case InfraError.notFound(let name): "\(name) was not found"
        case TofuError.failed(let step, let message): "\(step): \(message)"
        case TofuError.missingOutput(let output): "the module has no \(output) output"
        case InfraError.enrollTimeout: "the machine did not enroll in time"
        case InfraError.enrollFailed: "the machine could not install or enroll hostd"
        default: String(describing: error)
        }
    }
}
