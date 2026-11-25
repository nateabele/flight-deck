import XCTest
import FleetKit
import Foundation
import HostKit
import IntakeKit
import Network
@testable import FlightDeck

/// Canned HTTP for the infra tests: answers by exact URL and records every request, so no test
/// ever reaches a real cloud or Tailscale API. An unknown URL is a 404, which fails the test
/// loudly instead of handing back an empty body that decodes as "nothing there"; `statuses`
/// makes a URL fail with a chosen status instead.
final class FakeHTTP: HTTPFetching, @unchecked Sendable {
    struct Request: Equatable {
        let method: String
        let url: String
        let headers: [String: String]
        let body: Data?
    }

    private let lock = NSLock()
    private let responses: [String: String]
    private let responseHeaders: [String: [String: String]]
    private let statuses: [String: Int]
    private var recorded: [Request] = []

    init(responses: [String: String] = [:], responseHeaders: [String: [String: String]] = [:],
         statuses: [String: Int] = [:]) {
        self.responses = responses
        self.responseHeaders = responseHeaders
        self.statuses = statuses
    }

    var requests: [Request] { lock.withLock { recorded } }

    func lastBody(for url: String) -> Data? {
        requests.last { $0.url == url }?.body
    }

    func get(_ url: URL, headers: [String: String]) async throws -> (Data, [String: String]) {
        try answer("GET", url, headers, nil)
    }

    func post(_ url: URL, headers: [String: String], body: Data) async throws -> (Data, [String: String]) {
        try answer("POST", url, headers, body)
    }

    func delete(_ url: URL, headers: [String: String]) async throws {
        _ = try answer("DELETE", url, headers, nil)
    }

    private func answer(_ method: String, _ url: URL, _ headers: [String: String], _ body: Data?) throws -> (Data, [String: String]) {
        let key = url.absoluteString
        lock.withLock { recorded.append(Request(method: method, url: key, headers: headers, body: body)) }
        if let status = statuses[key] { throw HTTPStatusError(status: status) }
        guard let text = responses[key] else { throw HTTPStatusError(status: 404) }
        return (Data(text.utf8), responseHeaders[key] ?? [:])
    }
}

/// The Tailscale OAuth client, held in memory: a test must never read or write the Keychain.
final class MemoryTailnetSecrets: TailnetSecretStoring, @unchecked Sendable {
    private let lock = NSLock()
    private var client: TailscaleOAuthClient?

    init(_ client: TailscaleOAuthClient? = nil) { self.client = client }

    func load() -> TailscaleOAuthClient? { lock.withLock { client } }
    func save(_ c: TailscaleOAuthClient) throws { lock.withLock { client = c } }
    func clear() { lock.withLock { client = nil } }
}

// MARK: - InfraService's seams (Task 14)

/// OpenTofu, scripted per step. Records each call by step name (`init`, `apply`, `output`,
/// `destroy`, `refresh`), the machine names destroyed, and the environment every runner was
/// built with, so a test can see exactly what reached the cloud — which here is nothing.
final class FakeTofu: TofuRunning, @unchecked Sendable {
    private let lock = NSLock()
    private var _calls: [String] = []
    private var _destroyed: Set<String> = []
    private var _environments: [[String: String]] = []
    private var _outputs: TofuOutputs?
    private var _failApply: TofuError?
    private var _failDestroy: TofuError?
    private var _gone = false
    private var _goneOnRefresh: Set<String> = []
    private var _afterApply: (@Sendable (URL) async -> Void)?

    var calls: [String] { lock.withLock { _calls } }
    var destroyed: Set<String> { lock.withLock { _destroyed } }
    var environments: [[String: String]] { lock.withLock { _environments } }
    var outputs: TofuOutputs? { get { lock.withLock { _outputs } } set { lock.withLock { _outputs = newValue } } }
    var failApply: TofuError? { get { lock.withLock { _failApply } } set { lock.withLock { _failApply = newValue } } }
    var failDestroy: TofuError? { get { lock.withLock { _failDestroy } } set { lock.withLock { _failDestroy = newValue } } }
    private var _failInit: TofuError?
    var failInit: TofuError? { get { lock.withLock { _failInit } } set { lock.withLock { _failInit = newValue } } }
    var refreshGone: Bool { get { lock.withLock { _gone } } set { lock.withLock { _gone = newValue } } }
    /// Machines (by work directory name) whose refresh finds the instance gone, when
    /// `refreshGone` would say so for every one.
    var goneOnRefresh: Set<String> { get { lock.withLock { _goneOnRefresh } } set { lock.withLock { _goneOnRefresh = newValue } } }
    var afterApply: (@Sendable (URL) async -> Void)? {
        get { lock.withLock { _afterApply } } set { lock.withLock { _afterApply = newValue } }
    }

    func built(environment: [String: String]) -> FakeTofu {
        lock.withLock { _environments.append(environment) }
        return self
    }

    private func record(_ step: String) { lock.withLock { _calls.append(step) } }

    func initialize(workdir: URL) async throws {
        record("init")
        if let failInit { throw failInit }
    }

    /// When set, every `apply` suspends here until the test opens it.
    let applyGate = ApplyGate()
    private var _hold = false
    var holdApply: Bool { get { lock.withLock { _hold } } set { lock.withLock { _hold = newValue } } }

    private var _state: [String: [TofuResource]] = [:]
    private var _upChanges: [TofuChange]?
    private var _foreign: [String: [TofuChange]] = [:]
    /// Each work directory's state, by machine name: what `resources` reads and a destroy plan deletes.
    var state: [String: [TofuResource]] { get { lock.withLock { _state } } set { lock.withLock { _state = newValue } } }
    /// What an `up` plan answers in place of creating `created(name)`: an import, say.
    var upChanges: [TofuChange]? { get { lock.withLock { _upChanges } } set { lock.withLock { _upChanges = newValue } } }
    /// Deletes a destroy plan adds for a machine, beyond its state: resources Flight Deck never made.
    var foreign: [String: [TofuChange]] { get { lock.withLock { _foreign } } set { lock.withLock { _foreign = newValue } } }

    /// What an `up` of `name` creates.
    static func created(_ name: String) -> [TofuResource] {
        [TofuResource(address: "aws_instance.this", type: "aws_instance", id: "i-\(name)"),
         TofuResource(address: "aws_security_group.this", type: "aws_security_group", id: "sg-\(name)")]
    }

    func plan(workdir: URL, destroy: Bool) async throws -> [TofuChange] {
        let name = workdir.lastPathComponent
        record(destroy ? "plan -destroy" : "plan")
        guard destroy else {
            return upChanges ?? Self.created(name).map {
                TofuChange(address: $0.address, type: $0.type, managed: true, actions: ["create"], importing: false, id: nil)
            }
        }
        return (state[name] ?? []).map {
            TofuChange(address: $0.address, type: $0.type, managed: true, actions: ["delete"], importing: false, id: $0.id)
        } + (foreign[name] ?? [])
    }

    func applyPlan(workdir: URL, destroy: Bool, progress: @escaping @Sendable (TofuProgress) -> Void) async throws {
        destroy ? try await destroyPlan(workdir: workdir) : try await apply(workdir: workdir, progress: progress)
    }

    func resources(workdir: URL) async throws -> [TofuResource] { state[workdir.lastPathComponent] ?? [] }

    private func apply(workdir: URL, progress: @escaping @Sendable (TofuProgress) -> Void) async throws {
        record("apply")
        if holdApply { await applyGate.wait() }
        // Created before any failure: a failed apply can still leave resources behind.
        lock.withLock { _state[workdir.lastPathComponent] = Self.created(workdir.lastPathComponent) }
        // From a background-priority thread, as the live runner's stdout reader is: a caller
        // that hops each event to the main actor without waiting can see them after it moved on.
        await Task.detached(priority: .background) {
            progress(TofuProgress(resource: "aws_instance.this", action: "create", done: false))
            progress(TofuProgress(resource: "aws_instance.this", action: "create", done: true))
        }.value
        if let failApply { throw failApply }
        await afterApply?(workdir)
    }

    private func destroyPlan(workdir: URL) async throws {
        record("destroy")
        if let failDestroy { throw failDestroy }
        lock.withLock {
            _destroyed.insert(workdir.lastPathComponent)
            _state[workdir.lastPathComponent] = nil
        }
    }

    func outputs(workdir: URL) async throws -> TofuOutputs {
        record("output")
        guard let outputs else { throw TofuError.missingOutput("fd_address") }
        return outputs
    }

    /// When set, every refresh suspends here until the test opens `refreshGate`.
    let refreshGate = ApplyGate()
    private var _holdRefresh = false
    var holdRefresh: Bool { get { lock.withLock { _holdRefresh } } set { lock.withLock { _holdRefresh = newValue } } }

    func refreshShowsGone(workdir: URL) async throws -> Bool {
        record("refresh")
        if holdRefresh { await refreshGate.wait() }
        return refreshGone || goneOnRefresh.contains(workdir.lastPathComponent)
    }
}

/// Suspends every `wait()` until `open()`; later waits pass straight through.
actor ApplyGate {
    private var opened = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    func wait() async {
        if opened { return }
        await withCheckedContinuation { waiters.append($0) }
    }
    func open() {
        opened = true
        waiters.forEach { $0.resume() }
        waiters = []
    }
}

/// A signed-in account with room for any machine, whose console output a test chooses.
final class FakeAccount: CloudAccount, ComputeAPIEnabling, @unchecked Sendable {
    let cloud: String
    private let lock = NSLock()
    private var _status: AccountStatus = .ready(identity: "123456789012")
    private var _console: String?
    private var _owned: [OwnedResource] = []
    private var _deleted: [OwnedResource] = []
    private var _owners: [String] = []
    private var _listError: Error?

    init(cloud: String = "aws") { self.cloud = cloud }

    /// What `listOwned` finds, whatever owner it is asked for; `owners` records what it was asked.
    var owned: [OwnedResource] { get { lock.withLock { _owned } } set { lock.withLock { _owned = newValue } } }
    var deleted: [OwnedResource] { lock.withLock { _deleted } }
    var owners: [String] { lock.withLock { _owners } }
    /// When set, `listOwned` throws it: an account the scan cannot read.
    var listError: Error? { get { lock.withLock { _listError } } set { lock.withLock { _listError = newValue } } }

    var accountStatus: AccountStatus { get { lock.withLock { _status } } set { lock.withLock { _status = newValue } } }
    var console: String? { get { lock.withLock { _console } } set { lock.withLock { _console = newValue } } }

    func status() async -> AccountStatus { accountStatus }
    func signIn() async throws {}
    private var _quota = QuotaCheck(ok: true, have: 64, need: 2, increaseURL: nil)
    /// What `quota` answers, for every region and type.
    var quotaResult: QuotaCheck { get { lock.withLock { _quota } } set { lock.withLock { _quota = newValue } } }
    func quota(region: String, instanceType: String) async throws -> QuotaCheck { quotaResult }
    private var _compute: Result<ComputeAPIResult, Error> = .success(.enabled)
    private var _computeCalls = 0
    /// What `enableComputeAPI` answers, and how often it was asked.
    var computeResult: Result<ComputeAPIResult, Error> {
        get { lock.withLock { _compute } } set { lock.withLock { _compute = newValue } }
    }
    var computeCalls: Int { lock.withLock { _computeCalls } }
    func enableComputeAPI() async throws -> ComputeAPIResult {
        try lock.withLock { _computeCalls += 1; return try _compute.get() }
    }
    func providerEnvironment() -> [String: String] { ["AWS_PROFILE": "example"] }
    func moduleVars() -> [String: String] { cloud == "gcp" ? ["project": "example-project"] : [:] }
    func consoleOutput(instanceID: String, region: String) async -> String? { console }
    private var _ended = false
    /// What `instanceEnded` answers: the machine powered itself off.
    var ended: Bool { get { lock.withLock { _ended } } set { lock.withLock { _ended = newValue } } }
    func instanceEnded(instanceID: String, region: String) async -> Bool { ended }
    func listOwned(owner: String) async throws -> [OwnedResource] {
        try lock.withLock {
            _owners.append(owner)
            if let _listError { throw _listError }
            return _owned
        }
    }
    func deleteOwned(_ resource: OwnedResource) async throws {
        lock.withLock { _deleted.append(resource); _owned.removeAll { $0 == resource } }
    }
}

/// A path monitor the test fires by hand.
@MainActor
final class ManualPathTrigger {
    private var handlers: [() -> Void] = []
    final class Handle: HostLinkCancellable { func cancel() {} }
    func watch(_ onChange: @escaping () -> Void) -> HostLinkCancellable {
        handlers.append(onChange)
        return Handle()
    }
    func fire() { handlers.forEach { $0() } }
}

/// Every notification the Reaper sends, in order. `UNUserNotificationCenter.current()` traps in
/// the test bundle, so nothing a test reaches may use the real one.
final class SpyInfraNotifier: InfraNotifying, @unchecked Sendable {
    struct Sent: Equatable { let id: String; let title: String; let body: String }
    private let lock = NSLock()
    private var _sent: [Sent] = []
    var sent: [Sent] { lock.withLock { _sent } }
    func notify(id: String, title: String, body: String) {
        lock.withLock { _sent.append(Sent(id: id, title: title, body: body)) }
    }
}

/// Records each `on_online` launch and lets the test end it, so no hook is a real process.
final class FakeOnOnlineSpawner: OnOnlineSpawning, @unchecked Sendable {
    final class Process: OnOnlineProcess, @unchecked Sendable {
        let launch: OnOnlineLaunch
        fileprivate let onExit: @Sendable (OnOnlineExit) -> Void
        private let lock = NSLock()
        private var _terminated = false
        var terminated: Bool { lock.withLock { _terminated } }
        init(_ launch: OnOnlineLaunch, onExit: @escaping @Sendable (OnOnlineExit) -> Void) { self.launch = launch; self.onExit = onExit }
        func terminate() { lock.withLock { _terminated = true } }
        func finish(_ exit: OnOnlineExit) { onExit(exit) }
    }
    private let lock = NSLock()
    private var _started: [Process] = []
    var started: [Process] { lock.withLock { _started } }
    /// Runs inside `spawn`, before it returns: what the registry holds when the process starts.
    var onSpawn: ((OnOnlineLaunch) -> Void)?
    var failure: Error?
    func spawn(_ launch: OnOnlineLaunch, onExit: @escaping @Sendable (OnOnlineExit) -> Void) throws -> OnOnlineProcess {
        onSpawn?(launch)
        if let failure { throw failure }
        let process = Process(launch, onExit: onExit)
        lock.withLock { _started.append(process) }
        return process
    }
}

struct ConstantPrice: PriceSource {
    let hourly: Double
    func hourly(_ q: PriceQuery) async throws -> Double { hourly }
}

/// A host connection that completes the hello handshake the moment it starts, if its host is
/// "up"; otherwise it waits until the test brings the host up. Answers `host.info` with what
/// `info` returns, so a test chooses the host's `idleSince`.
final class InfraHostConnection: HostLinkConnection {
    var onReady: (() -> Void)?
    var onText: ((String) -> Void)?
    var onClosed: (() -> Void)?
    var remoteAddress: String?
    let slot: UUID
    let isUp: () -> Bool
    let info: () -> HostInfo
    private(set) var acked = false

    init(slot: UUID, isUp: @escaping () -> Bool, info: @escaping () -> HostInfo = { InfraHostDialer.defaultInfo }) {
        self.slot = slot; self.isUp = isUp; self.info = info
    }

    func start() { if isUp() { ack() } }
    func send(_ text: String) {
        guard acked, case .request(let id, .hostInfo)? = try? HostWire.decode(HostClientFrame.self, from: text) else { return }
        onText?(try! HostWire.encode(HostServerFrame.reply(id: id, .hostInfo(info()))))
    }
    func ping(onPong: @escaping () -> Void) { onPong() }
    func cancel() { onReady = nil; onText = nil; onClosed = nil }

    /// The host goes away: the link sees its connection close.
    func drop() {
        acked = false
        onClosed?()
    }

    func ack() {
        guard !acked, let onReady else { return }
        acked = true
        onReady()
        onText?(try! HostWire.encode(HostServerFrame.helloAck(protocolVersion: .current, capabilities: [.hostInfo],
                                                               hostName: "cloud")))
    }
}

/// Dials `InfraHostConnection`s and brings a host's links online when the test says so.
@MainActor
final class InfraHostDialer: HostLinkDialing {
    private(set) var connections: [InfraHostConnection] = []
    private var up: Set<UUID> = []
    /// What each host answers `host.info` with; `defaultInfo` (busy) when unset.
    var infos: [UUID: HostInfo] = [:]

    nonisolated static let defaultInfo = HostInfo(hostName: "cloud", platform: "Linux", osVersion: "Ubuntu 24.04", arch: "x86_64",
                                                  hostdVersion: "1.0", xcode: [], docker: nil, diskFreeBytes: 1 << 30)

    final class Handle: HostLinkCancellable { func cancel() {} }

    func bringUp(_ slot: UUID) {
        up.insert(slot)
        for c in connections where c.slot == slot { c.ack() }
    }

    func takeDown(_ slot: UUID) {
        up.remove(slot)
        for c in connections where c.slot == slot { c.drop() }
    }

    func connection(to endpoint: NWEndpoint, key: FleetDeviceKey) -> HostLinkConnection {
        let slot = key.slot
        let c = InfraHostConnection(slot: slot, isUp: { [weak self] in
            MainActor.assumeIsolated { self?.up.contains(slot) ?? false }
        }, info: { [weak self] in
            MainActor.assumeIsolated { self?.infos[slot] ?? InfraHostDialer.defaultInfo }
        })
        connections.append(c)
        return c
    }

    func browse(serviceName: String, onChange: @escaping ([NWEndpoint]) -> Void) -> HostLinkCancellable { Handle() }
    func watchPath(onChange: @escaping () -> Void) -> HostLinkCancellable { Handle() }
}

extension InfraMachine {
    static let fixtureNow = Date(timeIntervalSince1970: 1_800_000_000)

    static func fixture(name: String, repoRoot: String = "/repo", cloud: String = "aws", instanceType: String = "t3.small",
                        region: String = "us-east-1", state: InfraState = .ready, slot: UUID? = nil,
                        network: NetworkMode = .public, hourlyUSD: Double? = 0.5,
                        createdAt: Date = InfraMachine.fixtureNow,
                        deadline: Date = InfraMachine.fixtureNow.addingTimeInterval(3600),
                        machineDeadline: Date? = nil, enrollingSince: Date? = nil) -> InfraMachine {
        InfraMachine(name: name, repoRoot: repoRoot, cloud: cloud, instanceType: instanceType, region: region, slot: slot,
                     state: state, failure: nil, network: network, createdAt: createdAt, deadline: deadline,
                     idle: .init(seconds: 1800), allowCIDR: nil, instanceID: "i-1", address: nil, hourlyUSD: hourlyUSD,
                     machineDeadline: machineDeadline, enrollingSince: enrollingSince)
    }
}

/// Everything `InfraService` touches, faked: registry and ledger in a temp directory, a
/// `HostService` over an in-memory Keychain and `InfraHostDialer`, a fake `tofu` binary for the
/// resolver to find, `FakeTofu` for every OpenTofu step, a constant price, and a tailnet that is
/// absent until `tailnetAvailable` installs one. The service is built on first use, so a test
/// may change the environment before then.
@MainActor
final class InfraHarness {
    enum Step { case applied }

    let root: URL
    let repo: URL
    let registry: InfraRegistry
    let ledger: CostLedger
    let budgets: SessionBudgets
    let provenance: ResourceProvenance
    let dialer = InfraHostDialer()
    /// The one clock for everything: the hosts' links, the Reaper, and the service's `now`.
    let clock = ManualHostLinkClock(now: InfraMachine.fixtureNow)
    let hosts: HostService
    let tofu = FakeTofu()
    let account = FakeAccount()
    let gcpAccount = FakeAccount(cloud: "gcp")
    var now: Date { clock.now }
    var budget = BudgetSettings.default
    var events: [InfraEvent] = []
    var enrollTimeout: TimeInterval = 600
    var instancePoll: TimeInterval = 30
    var consoleOutput: String? { get { account.console } set { account.console = newValue } }
    var tailnet: TailnetIntegration
    var resolver: ToolResolver
    var publicIPCalls = 0
    /// What `env.publicIP` answers: this Mac's public address as the cloud sees it.
    var publicIP = "203.0.113.9"
    /// How many of the next `env.publicIP` calls fail, as a lookup on a network that is not up yet.
    var publicIPFailures = 0
    var controllerID = "00000000-0000-4000-8000-000000000001"
    /// Every `on_online` hook the service starts, and the notifications a failed one sends.
    let spawner = FakeOnOnlineSpawner()
    let seeder = FakeStoreSeeder()
    let seedGate = SeedGate()
    let hookNotifier = SpyInfraNotifier()
    /// What `env.baseEnvironment` answers; a test may make it slow or record where it ran.
    var baseEnvironment: @Sendable () async -> [String: String] = { ["PATH": "/usr/bin:/bin:/login/shell/bin"] }

    /// How long a fake `tofu` or `tailscale` may take to answer. Production's short limits tell a
    /// wedged tool from a working one; here every tool is a shell script, and on a loaded full run
    /// starting one took longer than those limits, which read as "missing" or "not running".
    nonisolated static let processTimeout: TimeInterval = 60
    /// How long a test waits for something that runs in its own task (a timer-driven pass, a
    /// streamed reply). A deadline, so it costs nothing when the thing happens; generous, because
    /// on a loaded full run a pass that takes milliseconds alone took seconds.
    nonisolated static let waitDeadline: TimeInterval = 60

    lazy var service: InfraService = InfraService(registry: registry, ledger: ledger, budgets: budgets, provenance: provenance,
                                                  hosts: hosts, env: environment())

    /// `tofuProbeDelay` slows the fake `tofu`'s version check, as a loaded machine slows the
    /// start of every process.
    init(tofuProbeDelay: TimeInterval = 0) throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("infra-h-\(UUID().uuidString)")
        repo = root.appendingPathComponent("repo")
        let presets = root.appendingPathComponent("presets")
        for preset in ["aws-linux", "gcp-linux"] {
            let dir = presets.appendingPathComponent(preset)
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try "# \(preset)\n".write(to: dir.appendingPathComponent("main.tf"), atomically: true, encoding: .utf8)
        }
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        registry = InfraRegistry(fileURL: root.appendingPathComponent("infra.json"), workRoot: root.appendingPathComponent("infra"))
        ledger = CostLedger(fileURL: root.appendingPathComponent("infra-ledger.json"))
        budgets = SessionBudgets(fileURL: root.appendingPathComponent("infra-budgets.json"))
        provenance = ResourceProvenance(fileURL: root.appendingPathComponent("infra-provenance.json"))
        hosts = HostService(registry: HostRegistry(fileURL: root.appendingPathComponent("hosts.json"), secrets: InMemoryHostSecretStore()),
                            controllerName: "test-mac", dial: dialer, clock: clock)
        tailnet = TailnetIntegration(cli: nil, http: FakeHTTP(), secrets: MemoryTailnetSecrets(), cliTimeout: Self.processTimeout)
        let tofuBinary = try FakeExecutable.make("tofu", script: "sleep \(tofuProbeDelay); echo 'OpenTofu v1.8.11'")
        resolver = ToolResolver(searchPath: [tofuBinary.deletingLastPathComponent()], managedRoot: root.appendingPathComponent("tools"),
                                runner: SystemCommandRunner(), downloader: ToolResolverTests.NoDownload(),
                                versionTimeout: Self.processTimeout, environment: ["PATH": "/usr/bin:/bin"],
                                spaceFreeRoot: root.appendingPathComponent("tools-nospace"))
    }

    deinit { try? FileManager.default.removeItem(at: root) }

    private func environment() -> InfraEnvironment {
        let tofu = tofu
        return InfraEnvironment(
            tofu: { _, environment in tofu.built(environment: environment) },
            resolver: resolver,
            accounts: ["aws": account, "gcp": gcpAccount],
            prices: PriceCatalog(sources: ["aws": ConstantPrice(hourly: 0.5), "gcp": ConstantPrice(hourly: 0.5)],
                                 cacheURL: root.appendingPathComponent("prices.json")),
            tailnet: tailnet,
            publicIP: { [weak self] in
                try await MainActor.run {
                    guard let self else { return "203.0.113.9" }
                    self.publicIPCalls += 1
                    if self.publicIPFailures > 0 {
                        self.publicIPFailures -= 1
                        throw URLError(.notConnectedToInternet)
                    }
                    return self.publicIP
                }
            },
            presetsRoot: root.appendingPathComponent("presets"),
            installer: (base: "https://example.com/hostd", sha256: String(repeating: "a", count: 64)),
            controllerName: "test-mac",
            controllerID: controllerID,
            now: { [clock] in clock.now },
            // Weak: an `up` a test left running (its wait gave up) can outlive the harness, and
            // an unowned read here then crashed the whole xctest process.
            budget: { [weak self] in self?.budget ?? .default },
            notifier: hookNotifier,
            onOnline: spawner,
            seeder: seeder,
            seedGate: seedGate,
            cli: URL(fileURLWithPath: "/Applications/Flight Deck.app/Contents/MacOS/flightdeck"),
            controlSocket: URL(fileURLWithPath: "/tmp/fd-test/control.sock"),
            baseEnvironment: baseEnvironment,
            enrollTimeout: enrollTimeout,
            instancePoll: instancePoll,
            tailnetJoin: (interval: 0.01, timeout: 1),
            launchGrace: 0)
    }

    /// Brings the host named like the machine online as soon as `step` has happened.
    func hostComesOnline(after step: Step) {
        tofu.afterApply = { [weak self] workdir in
            await self?.hostOnline(workdir.lastPathComponent)
        }
    }

    func hostOnline(_ name: String) {
        guard case .success(let record) = hosts.registry.resolve(name: name) else { return }
        dialer.bringUp(record.slot)
    }

    /// A running tailnet with an OAuth client for it, on which the machine `fd-<name>` has
    /// joined with `nodeIP`.
    /// `cliDelay` slows each run of the fake `tailscale`, as a loaded machine does.
    func tailnetAvailable(nodeIP: String, cliDelay: TimeInterval = 0) {
        let status = #"{"BackendState":"Running","CurrentTailnet":{"Name":"example-tailnet.ts.net"},"Self":{"TailscaleIPs":["100.64.0.2"]}}"#
        let cli = try! FakeExecutable.make("tailscale", script: "sleep \(cliDelay); echo '\(status)'")
        let api = "https://api.tailscale.com/api/v2/"
        let http = FakeHTTP(responses: [
            api + "oauth/token": #"{"access_token":"tok"}"#,
            api + "tailnet/-/keys": #"{"key":"tskey-auth-EXAMPLE"}"#,
            api + "tailnet/-/devices": #"{"devices":[{"id":"7","hostname":"fd-gpu","addresses":["\#(nodeIP)"],"nodeKey":"nodekey:example","tags":["tag:flightdeck-cloud"]}]}"#,
            api + "device/7": "",
        ])
        tailnet = TailnetIntegration(cli: cli, http: http, secrets: MemoryTailnetSecrets(
            TailscaleOAuthClient(id: "k", secret: "s", tailnet: "example-tailnet.ts.net")), cliTimeout: Self.processTimeout)
    }

    /// `fd.auto.tfvars.json` as `up` wrote it.
    func tfvars(_ name: String) throws -> [String: Any] {
        let url = registry.workdir(for: name).appendingPathComponent("module").appendingPathComponent(InfraWorkdir.varsFile)
        return try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any] ?? [:]
    }

    /// A machine as `up` leaves one: enrolled as a host that is online, its work directory and
    /// `fd.auto.tfvars.json` in place, and its cost segment open since `createdAt`.
    @discardableResult
    func readyMachine(_ name: String, deadline: Date? = nil, idle: HostKit.Duration = .init(seconds: 1800),
                      hourlyUSD: Double? = 0.5, createdAt: Date? = nil, network: NetworkMode = .public,
                      allowCIDR: String? = "203.0.113.9/32", session: UUID? = nil) throws -> InfraMachine {
        let createdAt = createdAt ?? now
        let slot = try hosts.enroll(key: .mint(), name: name, endpoints: ["198.51.100.7:47410"]).slot
        dialer.bringUp(slot)
        var m = InfraMachine.fixture(name: name, slot: slot, network: network, hourlyUSD: hourlyUSD, createdAt: createdAt,
                                     deadline: deadline ?? now.addingTimeInterval(4 * 3600))
        m.idle = idle
        m.allowCIDR = network == .public ? allowCIDR : nil
        m.address = "198.51.100.7"
        m.session = session
        try registry.upsert(m)
        try prepareWorkdir(name)
        // As `up` leaves it: the state holds what it created, and the provenance says so.
        tofu.state[name] = FakeTofu.created(name)
        try provenance.record(FakeTofu.created(name).map {
            ProvenanceRecord(cloud: m.cloud, type: $0.type, id: $0.id, address: $0.address, machine: name, createdAt: createdAt)
        })
        let vars: [String: Any] = ["fd_name": name, "fd_allow_cidr": m.allowCIDR ?? ""]
        try JSONSerialization.data(withJSONObject: vars).write(
            to: registry.workdir(for: name).appendingPathComponent("module").appendingPathComponent(InfraWorkdir.varsFile))
        if let hourlyUSD { try ledger.open(name: name, hourlyUSD: hourlyUSD, at: createdAt, session: session) }
        return m
    }

    /// Records `id` as a resource Flight Deck created, as an `up` would have.
    func recordCreated(_ type: String, _ id: String, cloud: String = "aws", machine: String = "old") throws {
        try provenance.record([ProvenanceRecord(cloud: cloud, type: type, id: id, address: "\(type).this", machine: machine, createdAt: now)])
    }

    /// What `name`'s host answers `host.info` with from now on.
    func hostInfo(_ name: String, idleSince: Date?) {
        guard case .success(let record) = hosts.registry.resolve(name: name) else { return }
        var info = InfraHostDialer.defaultInfo
        info.idleSince = idleSince
        dialer.infos[record.slot] = info
    }

    /// A work directory as `up` leaves one once OpenTofu has state, so `down` has something to destroy.
    func prepareWorkdir(_ name: String) throws {
        try FileManager.default.createDirectory(at: registry.workdir(for: name).appendingPathComponent("module"),
                                                withIntermediateDirectories: true)
    }
}

// MARK: - The setup sheet's seams (Task 18)

/// A `CloudSetupModel` over an `InfraHarness`: fake AWS and GCP accounts, a tailnet in the
/// chosen mode (a fake `tailscale` CLI for a running one), the policy endpoint answering
/// `policy` with an `ETag`, and spies for every URL opened, every string copied, the
/// clipboard read and each command run on a host. Nothing reaches a real API.
@MainActor
final class CloudSetupHarness {
    let infra: InfraHarness
    let http: FakeHTTP
    let secrets: MemoryTailnetSecrets
    let tailnet: TailnetIntegration
    /// What the model's closures record into, held by them strongly: a test may keep only
    /// `harness.model`, and the harness itself is then gone.
    @MainActor final class Spies {
        var opened: [URL] = []
        var copied: String?
        var ran: [(host: String, command: [String])] = []
        var runOutput = "Linux example 6.8.0 x86_64 GNU/Linux\n"
        var runError: Error?
        /// The secret each "clear the clipboard if it still holds this" was asked about.
        var clearedSecrets: [String] = []
        /// Seconds the fake run takes; it honours cancellation, as the real one must.
        var runDelay: TimeInterval = 0
        /// What the clipboard holds now: a test changes it while the model watches.
        var clipboard: String?
    }
    let spies = Spies()
    var opened: [URL] { spies.opened }
    var copied: String? { spies.copied }
    var ran: [(host: String, command: [String])] { spies.ran }
    var runOutput: String { get { spies.runOutput } set { spies.runOutput = newValue } }
    var runError: Error? { get { spies.runError } set { spies.runError = newValue } }
    var savedOAuth: TailscaleOAuthClient? { secrets.load() }
    var clearedSecrets: [String] { spies.clearedSecrets }
    /// How long the test step's run may take before it is abandoned.
    var testRunTimeout: TimeInterval = 180

    lazy var model = CloudSetupModel(
        service: infra.service, tailnet: tailnet, accounts: ["aws": infra.account, "gcp": infra.gcpAccount],
        open: { [spies] in spies.opened.append($0) }, clipboard: { [spies] in spies.clipboard },
        copy: { [spies] in spies.copied = $0 },
        clearClipboard: { [spies] in spies.clearedSecrets.append($0) }, resolver: infra.resolver,
        budget: { [infra] in infra.budget },
        run: { [spies] host, command, _ in
            spies.ran.append((host, command))
            if spies.runDelay > 0 { try await Task.sleep(nanoseconds: UInt64(spies.runDelay * 1e9)) }
            if let runError = spies.runError { throw runError }
            return spies.runOutput
        },
        workRoot: infra.repo, testRunTimeout: testRunTimeout, pollInterval: 0.01)

    static let policyURL = "https://api.tailscale.com/api/v2/tailnet/-/acl"
    static let keysURL = "https://api.tailscale.com/api/v2/tailnet/-/keys"
    /// The token the Tailscale tests copy, and the key URL revoking it calls.
    static let token = "tskey-api-kTok1-TOKENSECRET"
    static let tokenURL = keysURL + "/kTok1"
    static let createdClient = #"{"id":"kNew1","key":"tskey-client-kNew1-NEWSECRET","keyType":"client"}"#

    init(tailnet mode: TailnetMode = .notConfigured(tailnet: "example-tailnet.ts.net"),
         aws: AccountStatus = .ready(identity: "123456789012"), quota: QuotaCheck? = nil,
         policy: String = "{\n  \"acls\": []\n}\n", clipboard: String? = nil,
         extraResponses: [String: String] = [:], statuses: [String: Int] = [:]) throws {
        infra = try InfraHarness()
        infra.account.accountStatus = aws
        if let quota { infra.account.quotaResult = quota }
        spies.clipboard = clipboard
        let responses = [Self.policyURL: policy, Self.keysURL: Self.createdClient, Self.tokenURL: ""]
            .merging(extraResponses) { $1 }
        http = FakeHTTP(responses: responses, responseHeaders: [Self.policyURL: ["ETag": "\"e1\""]], statuses: statuses)
        let client: TailscaleOAuthClient?
        let cli: URL?
        switch mode {
        case .notRunning:
            client = nil; cli = nil
        case .notConfigured(let name):
            client = nil; cli = try Self.runningCLI(name)
        case .available(let c):
            client = c; cli = try Self.runningCLI(c.tailnet)
        case .mismatch(let local, let other):
            client = TailscaleOAuthClient(id: "kOther", secret: "tskey-client-kOther-SECRET", tailnet: other)
            cli = try Self.runningCLI(local)
        }
        secrets = MemoryTailnetSecrets(client)
        tailnet = TailnetIntegration(cli: cli, http: http, secrets: secrets, cliTimeout: InfraHarness.processTimeout)
        infra.tailnet = tailnet
    }

    /// A `tailscale` that reports itself running on `tailnet` for every subcommand; its `lock
    /// status` decodes as lock off.
    static func runningCLI(_ tailnet: String) throws -> URL {
        let status = #"{"BackendState":"Running","CurrentTailnet":{"Name":"\#(tailnet)"},"Self":{"TailscaleIPs":["100.64.0.2"]}}"#
        return try FakeExecutable.make("tailscale", script: "echo '\(status)'")
    }
}

extension XCTestCase {
    /// The session the infra tests' machines belong to: `up` takes no machine without an owner.
    static var infraTab: UUID { UUID(uuidString: "00000000-0000-0000-0000-0000000000A1")! }
    static var infraOwner: InfraOwner { .session(infraTab) }
}

/// `StoreSeeding` that never reaches a host: records each seed and holds it open until the test
/// says how it ended, so a test can look at the gate and the record while it "fetches".
@MainActor
final class FakeStoreSeeder: StoreSeeding {
    struct Call { let repo: URL; let config: InfraConfig.SeedConfig; let host: String; let slot: UUID }
    private(set) var calls: [Call] = []
    private var pending: [CheckedContinuation<SeedResult, Never>] = []
    /// When set, every seed ends at once with this.
    var immediate: SeedResult?

    func seed(repo: URL, config: InfraConfig.SeedConfig, host: String, slot: UUID) async -> SeedResult {
        calls.append(Call(repo: repo, config: config, host: host, slot: slot))
        if let immediate { return immediate }
        return await withCheckedContinuation { pending.append($0) }
    }

    var waiting: Int { pending.count }

    func finish(_ result: SeedResult) {
        guard !pending.isEmpty else { return }
        pending.removeFirst().resume(returning: result)
    }
}
