import FleetKit
import HostKit
import IntakeKit
import XCTest
@testable import FlightDeck

@MainActor
final class CloudSetupModelTests: XCTestCase {
    func testTailscaleNotRunningOffersToOpenIt() async throws {
        let m = try CloudSetupHarness(tailnet: .notRunning).model
        await m.refresh()
        let s = m.step(.tailscale)
        XCTAssertFalse(s.skipped)
        XCTAssertEqual(s.state, .pending)
        XCTAssertEqual(s.action, "Open Tailscale")
    }

    func testSignedOutAWSOffersSignIn() async throws {
        let m = try CloudSetupHarness(aws: .signedOut(fix: "aws sso login --profile dev")).model
        await m.refresh()
        let s = m.steps.first { $0.id == .aws }!
        XCTAssertEqual(s.state, .failed); XCTAssertEqual(s.action, "Sign in")
    }

    func testQuotaTooLowOpensIncreasePage() async throws {
        let h = try CloudSetupHarness(quota: QuotaCheck(ok: false, have: 0, need: 4, increaseURL: URL(string: "https://example.invalid/quota")!))
        await h.model.perform(.quota)
        XCTAssertEqual(h.opened, [URL(string: "https://example.invalid/quota")!])
    }

    func testSkippingACloudLeavesItOutOfTheQuotaCheck() async throws {
        let h = try CloudSetupHarness(quota: QuotaCheck(ok: false, have: 0, need: 4, increaseURL: URL(string: "https://example.invalid/quota")!))
        h.model.skip(.aws)
        await h.model.perform(.quota)
        XCTAssertEqual(h.opened, [])
        XCTAssertTrue(h.model.steps.first { $0.id == .aws }!.skipped)
    }

    /// The whole test step against fakes: a 15-minute machine of the cheapest allowlisted type,
    /// `uname -a` run on it by name, and destroyed — the time and cost reported.
    func testRunTestUpsRunsUnameAndDestroys() async throws {
        let h = try CloudSetupHarness()
        h.infra.tofu.outputs = TofuOutputs(address: "198.51.100.7", instanceID: "i-1", hourlyUSD: nil)
        h.infra.hostComesOnline(after: .applied)
        h.runOutput = "Linux fd-setup-test 6.8.0-1012-aws aarch64 GNU/Linux\n"
        await h.model.runTest()
        let step = try XCTUnwrap(h.model.steps.first { $0.id == .test })
        XCTAssertEqual(step.state, .ok, step.detail)
        XCTAssertTrue(step.detail.contains("Linux fd-setup-test"), step.detail)
        XCTAssertTrue(step.detail.contains("est."), step.detail)
        XCTAssertEqual(h.ran.map(\.host), [CloudSetupModel.testMachineName])
        XCTAssertEqual(h.ran.first?.command, ["uname", "-a"])
        let vars = try XCTUnwrap(h.infra.tofu.environments.first)
        XCTAssertEqual(vars["AWS_PROFILE"], "example")
        XCTAssertTrue(h.infra.tofu.destroyed.contains(CloudSetupModel.testMachineName))
        XCTAssertNil(h.infra.registry.machine(named: CloudSetupModel.testMachineName), "nothing left running")
    }

    func testRunTestDestroysTheMachineWhenTheRunFails() async throws {
        let h = try CloudSetupHarness()
        h.infra.tofu.outputs = TofuOutputs(address: "198.51.100.7", instanceID: "i-1", hourlyUSD: nil)
        h.infra.hostComesOnline(after: .applied)
        h.runError = CloudSetupError.tailscaleNotRunning
        await h.model.runTest()
        XCTAssertEqual(h.model.steps.first { $0.id == .test }?.state, .failed)
        XCTAssertTrue(h.infra.tofu.destroyed.contains(CloudSetupModel.testMachineName))
        XCTAssertNil(h.infra.registry.machine(named: CloudSetupModel.testMachineName))
    }

    func testTestRunThatHangsIsAbandonedAndTheMachineDestroyed() async throws {
        let h = try CloudSetupHarness()
        h.testRunTimeout = 0.2
        h.infra.tofu.outputs = TofuOutputs(address: "198.51.100.7", instanceID: "i-1", hourlyUSD: nil)
        h.infra.hostComesOnline(after: .applied)
        h.runOutput = "never"
        h.spies.runDelay = 30
        await h.model.runTest()
        let step = try XCTUnwrap(h.model.steps.first { $0.id == .test })
        XCTAssertEqual(step.state, .failed)
        XCTAssertTrue(step.detail.contains("did not finish"), step.detail)
        XCTAssertTrue(h.infra.tofu.destroyed.contains(CloudSetupModel.testMachineName))
    }

    // MARK: - GCP: Compute Engine API (spec §9)

    func testEnablingComputeOpensTheConsoleWhenNotPermitted() async throws {
        let h = try CloudSetupHarness()
        let page = URL(string: "https://console.cloud.google.com/apis/library/compute.googleapis.com?project=example-project")!
        h.infra.gcpAccount.computeResult = .success(.needsConsole(page))
        await h.model.refresh()
        XCTAssertEqual(h.model.step(.gcp).action, CloudSetupModel.enableComputeAction)
        await h.model.perform(.gcp)
        XCTAssertEqual(h.infra.gcpAccount.computeCalls, 1)
        XCTAssertEqual(h.opened, [page])
    }

    /// The Compute Engine action is GCP's alone: on AWS it would start a sign-in instead.
    func testSignedInAWSOffersNoComputeEngineAction() async throws {
        let h = try CloudSetupHarness()
        await h.model.refresh()
        XCTAssertEqual(h.model.step(.aws).state, .ok)
        XCTAssertNil(h.model.step(.aws).action)
    }

    func testEnablingComputeThatWorksOpensNothing() async throws {
        let h = try CloudSetupHarness()
        await h.model.refresh()
        await h.model.perform(.gcp)
        XCTAssertEqual(h.infra.gcpAccount.computeCalls, 1)
        XCTAssertEqual(h.opened, [])
        XCTAssertEqual(h.model.step(.gcp).state, .ok)
        XCTAssertTrue(h.model.step(.gcp).detail.contains("Compute Engine API is enabled"), h.model.step(.gcp).detail)
    }

    // MARK: - Tools: download progress

    /// A download that reports halfway, then fails: what reached the sheet is the progress.
    struct HalfwayDownload: ToolDownloading {
        func fetch(_ u: URL, progress: @escaping @Sendable (Double) -> Void) async throws -> URL {
            progress(0.5)
            throw ToolError.downloadFailed(.aws, "offline")
        }
    }

    func testToolsStepPublishesDownloadProgress() async throws {
        let h = try CloudSetupHarness()
        let tofu = try FakeExecutable.make("tofu", script: "echo 'OpenTofu v1.8.11'")
        let root = h.infra.root
        h.infra.resolver = ToolResolver(searchPath: [tofu.deletingLastPathComponent()], managedRoot: root.appendingPathComponent("m"),
                                        runner: SystemCommandRunner(), downloader: HalfwayDownload(),
                                        versionTimeout: InfraHarness.processTimeout, environment: ["PATH": "/usr/bin:/bin"], spaceFreeRoot: root.appendingPathComponent("s"))
        h.model.skip(.gcp)
        var seen: [Double] = []
        let sink = h.model.$toolProgress.sink { if let p = $0 { seen.append(p) } }
        defer { sink.cancel() }
        await h.model.perform(.tools)
        XCTAssertTrue(seen.contains(0.5), "\(seen)")
        XCTAssertNil(h.model.toolProgress, "cleared once the step is done")
    }

    // MARK: - Allowlist editing

    func testAllowlistDraftParsesOnlyOnCommitAndKeepsWhatIsTyped() {
        var draft = AllowlistDraft(patterns: ["t3.*"])
        XCTAssertEqual(draft.text, "t3.*")
        draft.text = "t4g.*, "
        XCTAssertEqual(draft.text, "t4g.*, ", "a trailing comma survives typing")
        draft.text = "t4g.*, m7g.*large"
        XCTAssertEqual(draft.commit(), ["t4g.*", "m7g.*large"])
        draft.text = "  "
        XCTAssertNil(draft.commit(), "an emptied field keeps the previous value")
    }

    // MARK: - Launch never holds the main actor

    /// `resumeAfterLaunch` reaches OpenTofu, whose environment starts from the login shell's.
    /// That lookup must run off the main actor: a main-actor ticker keeps ticking while it blocks.
    func testResumeAfterLaunchAsksForTheBaseEnvironmentOffMain() async throws {
        let h = try InfraHarness()
        let probe = BaseEnvironmentProbe()
        h.baseEnvironment = { probe.slowLookup() }
        try h.readyMachine("gpu")
        var m = try XCTUnwrap(h.registry.machine(named: "gpu"))
        m.state = .destroying
        try h.registry.upsert(m)
        let ticker = Task { @MainActor in
            while !Task.isCancelled { probe.tick(); try? await Task.sleep(nanoseconds: 5_000_000) }
        }
        await h.service.resumeAfterLaunch()
        ticker.cancel()
        XCTAssertEqual(probe.calls, 1)
        XCTAssertFalse(probe.ranOnMain)
        XCTAssertGreaterThan(probe.ticksDuringLookup, 3, "the main actor was free while the lookup blocked")
        XCTAssertTrue(h.tofu.destroyed.contains("gpu"))
    }

    // MARK: - Live wiring helpers

    func testPublicIPAcceptsOnlyAnIPv4Address() async throws {
        let url = InfraLive.checkIPURL.absoluteString
        let good = FakeHTTP(responses: [url: "203.0.113.9\n"])
        let ip = try await InfraLive.publicIP(http: good)
        XCTAssertEqual(ip, "203.0.113.9")
        for bad in ["<html>captive portal</html>", "203.0.113", "203.0.113.256", "2001:db8::1", ""] {
            do { _ = try await InfraLive.publicIP(http: FakeHTTP(responses: [url: bad])); XCTFail(bad) } catch {}
        }
    }

    func testControllerIDIsMintedOnceAndKept() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("infra-id-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let first = try InfraLive.controllerID(directory: dir)
        XCTAssertNotNil(UUID(uuidString: first))
        XCTAssertEqual(try InfraLive.controllerID(directory: dir), first)
    }

    func testGCPProjectsAreListedThroughGcloud() async throws {
        let gc = try FakeExecutable.make("gcloud", script: #"""
        echo "$@" > "$(dirname "$0")/args"
        echo '[{"projectId":"example-project","name":"Example"},{"projectId":"example-two"}]'
        """#)
        let projects = try await GCPAccount(gcloud: gc, project: nil, runner: SystemCommandRunner()).projects()
        XCTAssertEqual(projects, ["example-project", "example-two"])
        let args = try String(contentsOf: gc.deletingLastPathComponent().appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("projects list --format=json"), args)
    }

    func testGCPComputeAPIEnabledOrPointedAtTheConsole() async throws {
        let ok = try FakeExecutable.make("gcloud", script: #"echo "$@" > "$(dirname "$0")/args""#)
        let enabled = try await GCPAccount(gcloud: ok, project: "example-project", runner: SystemCommandRunner()).enableComputeAPI()
        XCTAssertEqual(enabled, .enabled)
        let args = try String(contentsOf: ok.deletingLastPathComponent().appendingPathComponent("args"), encoding: .utf8)
        XCTAssertTrue(args.hasPrefix("services enable compute.googleapis.com --project example-project"), args)

        let denied = try FakeExecutable.make("gcloud", script: "echo 'ERROR: (gcloud.services.enable) PERMISSION_DENIED: Permission denied to enable service' >&2; exit 1")
        let result = try await GCPAccount(gcloud: denied, project: "example-project", runner: SystemCommandRunner()).enableComputeAPI()
        XCTAssertEqual(result, .needsConsole(URL(string: "https://console.cloud.google.com/apis/library/compute.googleapis.com?project=example-project")!))

        let broken = try FakeExecutable.make("gcloud", script: "echo 'ERROR: network unreachable' >&2; exit 1")
        do { _ = try await GCPAccount(gcloud: broken, project: "example-project", runner: SystemCommandRunner()).enableComputeAPI(); XCTFail() }
        catch {}
    }

    func testCloudPreferencesDefaultToTheSpecsBudgetAndSurviveAnOldBlob() throws {
        let old = try JSONEncoder().encode(Preferences())
        let decoded = try JSONDecoder().decode(Preferences.self, from: old)
        XCTAssertNil(decoded.cloud)
        let store = PreferencesStore(persistence: nil)
        XCTAssertEqual(store.cloud.budget, .default)
        XCTAssertEqual(store.cloud.budget.monthlyCapUSD, 50)
        XCTAssertEqual(store.cloud.budget.maxConcurrent, 2)
        store.updateCloud { $0.awsProfile = "dev"; $0.budget.monthlyCapUSD = 75 }
        let round = try JSONDecoder().decode(Preferences.self, from: JSONEncoder().encode(store.preferences))
        XCTAssertEqual(round.cloud?.awsProfile, "dev")
        XCTAssertEqual(round.cloud?.budget.monthlyCapUSD, 75)
    }

    // MARK: - Tailscale: Connect

    private typealias H = CloudSetupHarness

    /// Waits for the model to settle, failing after `seconds`.
    private func waitUntil(_ seconds: TimeInterval = 5, _ done: @MainActor () -> Bool,
                           file: StaticString = #filePath, line: UInt = #line) async throws {
        let deadline = Date().addingTimeInterval(seconds)
        while !done() {
            guard Date() < deadline else { return XCTFail("timed out", file: file, line: line) }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
    }

    /// The whole flow: Connect opens the token page and watches; the token copied there pays
    /// for the policy write (over its ETag), a scoped OAuth client in the Keychain, and its own
    /// revocation — and it is cleared off the clipboard.
    func testConnectWatchesTheClipboardThenDoesEverything() async throws {
        let h = try H(policy: "{\n  // ours\n  \"acls\": []\n}\n")
        await h.model.refresh()
        XCTAssertEqual(h.model.step(.tailscale).action, CloudSetupModel.connectAction)
        // The change is previewed before anything is pressed.
        XCTAssertEqual(h.model.policyDiff, CloudSetupModel.plannedPolicyDiff)
        XCTAssertTrue(CloudSetupModel.plannedPolicyDiff.contains("+"), CloudSetupModel.plannedPolicyDiff)
        XCTAssertTrue(CloudSetupModel.plannedPolicyDiff.contains("tag:flightdeck-cloud"))
        XCTAssertFalse(h.model.policyDiffApplied)
        await h.model.perform(.tailscale)
        XCTAssertEqual(h.opened.last, CloudSetupModel.keysPage)
        XCTAssertEqual(h.model.tailscalePhase, .watching)
        XCTAssertEqual(h.model.step(.tailscale).state, .running)

        h.spies.clipboard = "copied: \(H.token)"
        try await waitUntil { h.model.tailscalePhase == .idle }

        let step = h.model.step(.tailscale)
        XCTAssertEqual(step.state, .ok, step.detail)
        XCTAssertTrue(step.detail.contains("kNew1"), step.detail)
        XCTAssertEqual(h.savedOAuth, TailscaleOAuthClient(id: "kNew1", secret: "tskey-client-kNew1-NEWSECRET",
                                                          tailnet: "example-tailnet.ts.net"))
        XCTAssertEqual(h.clearedSecrets, [H.token])

        let policyWrite = try XCTUnwrap(h.http.requests.first { $0.method == "POST" && $0.url == H.policyURL })
        XCTAssertEqual(policyWrite.headers["If-Match"], "\"e1\"")
        XCTAssertEqual(policyWrite.headers["Authorization"], "Bearer \(H.token)")
        XCTAssertTrue(String(decoding: policyWrite.body ?? Data(), as: UTF8.self).contains("// ours"))
        XCTAssertTrue(h.model.policyDiffApplied)
        XCTAssertTrue(h.model.policyDiff?.contains("// ours") == true, "the exact diff, not the preview")

        let create = try XCTUnwrap(h.http.requests.first { $0.method == "POST" && $0.url == H.keysURL })
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: create.body ?? Data()) as? [String: Any])
        XCTAssertEqual(body["keyType"] as? String, "client")
        XCTAssertEqual(body["scopes"] as? [String], ["auth_keys", "devices:core"])
        XCTAssertEqual(body["tags"] as? [String], ["tag:flightdeck-cloud"])
        XCTAssertEqual(body["description"] as? String, CloudSetupModel.clientDescription)

        // The policy is written before the client: the tag must exist to be given to it.
        let order = h.http.requests.filter { $0.method != "GET" }.map { "\($0.method) \($0.url)" }
        XCTAssertEqual(order, ["POST \(H.policyURL)", "POST \(H.keysURL)", "DELETE \(H.tokenURL)"])

        // The checklist stays up, every item ticked, the revocation said to be expected, until Close.
        let run = try XCTUnwrap(h.model.connectRun)
        XCTAssertEqual(run.outcome, .succeeded)
        XCTAssertEqual(run.items.map(\.id), [.token, .tailnet, .policy, .client, .revoke], "no old client, no item for one")
        XCTAssertEqual(run.items.map(\.state), Array(repeating: .done, count: 5))
        XCTAssertTrue(run.items.last?.note?.contains("Invalidated") == true, run.items.last?.note ?? "")
        await h.model.refresh()
        XCTAssertNotNil(h.model.connectRun, "Check Again leaves a finished checklist up")
        h.model.closeConnectRun()
        XCTAssertNil(h.model.connectRun)
    }

    /// Anything else on the clipboard is left alone, and Check Again does not cut a watch off.
    func testWatchIgnoresOtherTextAndSurvivesCheckAgain() async throws {
        let h = try H(clipboard: "tskey-client-kSomething-SECRET and some words")
        await h.model.refresh()
        h.model.startWatching()
        try await Task.sleep(nanoseconds: 100_000_000)
        await h.model.refresh()
        XCTAssertEqual(h.model.tailscalePhase, .watching)
        XCTAssertFalse(h.http.requests.contains { $0.url.contains("tailnet/-/") })
        XCTAssertEqual(h.clearedSecrets, [])
        h.model.stopWatching()
        XCTAssertEqual(h.model.tailscalePhase, .idle)
        XCTAssertEqual(h.model.step(.tailscale).action, CloudSetupModel.connectAction)
    }

    func testWatchGivesUpAfterItsLimit() async throws {
        let h = try H()
        await h.model.refresh()
        h.model.startWatching(limit: 0.1)
        try await waitUntil { h.model.tailscalePhase == .idle }
        XCTAssertEqual(h.model.step(.tailscale).state, .failed)
        XCTAssertEqual(h.model.step(.tailscale).action, CloudSetupModel.connectAction)
    }

    /// A token that cannot read the policy stops there: no client, nothing revoked, and the
    /// same token is not taken again off the clipboard.
    func testBadTokenStopsBeforeAnyWrite() async throws {
        let h = try H(statuses: [H.policyURL: 401])
        await h.model.refresh()
        await h.model.connect(token: H.token)
        XCTAssertEqual(h.model.step(.tailscale).state, .failed)
        XCTAssertTrue(h.model.step(.tailscale).detail.contains("HTTP 401"), h.model.step(.tailscale).detail)
        XCTAssertFalse(h.http.requests.contains { $0.method != "GET" })
        XCTAssertNil(h.savedOAuth)
        let run = try XCTUnwrap(h.model.connectRun)
        XCTAssertEqual(run.outcome, .stopped)
        XCTAssertEqual(run.items.map(\.state), [.done, .done, .failed, .pending, .pending],
                       "the policy fails; what comes after it is left undone")

        h.spies.clipboard = H.token
        h.model.startWatching()
        XCTAssertNil(h.model.connectRun, "a new watch clears the last checklist")
        try await Task.sleep(nanoseconds: 100_000_000)
        XCTAssertEqual(h.model.tailscalePhase, .watching, "a used token is not taken twice")
        h.model.stopWatching()
    }

    /// A policy the patcher cannot place rules in safely: the rules go on the clipboard, the
    /// editor opens, and the step waits on Continue with nothing written.
    func testUnpatchablePolicyHandsOverTheRulesAndWaitsOnContinue() async throws {
        let h = try H(policy: "[not, an, object]")
        await h.model.refresh()
        await h.model.connect(token: H.token)
        XCTAssertTrue(h.copied?.contains("tag:flightdeck-cloud") == true)
        XCTAssertEqual(h.opened.last, CloudSetupModel.policyEditor)
        XCTAssertEqual(h.model.step(.tailscale).action, "Continue")
        XCTAssertFalse(h.http.requests.contains { $0.method != "GET" })
        await h.model.refresh()
        XCTAssertEqual(h.model.step(.tailscale).action, "Continue", "Check Again keeps the token for Continue")
    }

    /// Reconnect replaces the saved client, deleting the old one only when Flight Deck made it.
    func testReconnectDeletesOnlyAClientFlightDeckMade() async throws {
        let old = TailscaleOAuthClient(id: "kOld1", secret: "tskey-client-kOld1-OLD", tailnet: "example-tailnet.ts.net")
        let oldURL = H.keysURL + "/kOld1"
        let ours = try H(tailnet: .available(old),
                         extraResponses: [oldURL: #"{"id":"kOld1","description":"\#(CloudSetupModel.clientDescription)"}"#])
        await ours.model.refresh()
        XCTAssertEqual(ours.model.step(.tailscale).action, "Reconnect")
        await ours.model.connect(token: H.token)
        XCTAssertEqual(ours.savedOAuth?.id, "kNew1")
        XCTAssertTrue(ours.http.requests.contains { $0.method == "DELETE" && $0.url == oldURL })
        XCTAssertEqual(ours.model.connectRun?.items.first { $0.id == .oldClient }?.state, .done)

        let byHand = try H(tailnet: .available(old), extraResponses: [oldURL: #"{"id":"kOld1","description":"ci"}"#])
        await byHand.model.refresh()
        await byHand.model.connect(token: H.token)
        XCTAssertEqual(byHand.savedOAuth?.id, "kNew1")
        XCTAssertFalse(byHand.http.requests.contains { $0.method == "DELETE" && $0.url == oldURL })
        XCTAssertTrue(byHand.model.step(.tailscale).detail.contains("made by hand"), byHand.model.step(.tailscale).detail)
        let left = byHand.model.connectRun?.items.first { $0.id == .oldClient }
        XCTAssertEqual(left?.state, .skipped)
        XCTAssertEqual(byHand.model.connectRun?.outcome, .succeeded)
    }

    func testAPITokenParsing() {
        XCTAssertEqual(CloudSetupModel.parseAPIToken("x tskey-api-kAbc123-SeCrEt y")?.token, "tskey-api-kAbc123-SeCrEt")
        XCTAssertEqual(CloudSetupModel.parseAPIToken("tskey-api-kAbc123-SeCrEt")?.id, "kAbc123")
        XCTAssertNil(CloudSetupModel.parseAPIToken("tskey-client-kAbc123-SeCrEt"))
        XCTAssertNil(CloudSetupModel.parseAPIToken("tskey-auth-kAbc123-SeCrEt"))
    }
}

/// Where `env.baseEnvironment` ran, and how many main-actor ticks happened while it blocked.
final class BaseEnvironmentProbe: @unchecked Sendable {
    private let lock = NSLock()
    private var _ticks = 0, _calls = 0, _during = 0, _onMain = false
    var calls: Int { lock.withLock { _calls } }
    var ranOnMain: Bool { lock.withLock { _onMain } }
    var ticksDuringLookup: Int { lock.withLock { _during } }
    func tick() { lock.withLock { _ticks += 1 } }

    /// Blocks its thread for 300 ms, as a login shell's first lookup can for seconds.
    func slowLookup() -> [String: String] {
        let start = lock.withLock { () -> Int in
            _calls += 1
            _onMain = pthread_main_np() != 0
            return _ticks
        }
        Thread.sleep(forTimeInterval: 0.3)
        lock.withLock { _during = _ticks - start }
        return ["PATH": "/usr/bin:/bin"]
    }
}
