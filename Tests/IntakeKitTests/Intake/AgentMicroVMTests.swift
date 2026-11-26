import Darwin
import XCTest
@testable import IntakeKit

/// `AgentMicroVM` and `AgentRuntimeChoice` (planning v2 wave 2, stream H), as values: which
/// runtime a turn gets, what the supply must hold before a VM boots, what the launch hands the
/// VM's owner, and what the launch sweep removes. `AgentMicroVMIntegrationTests` boots real VMs.
final class AgentMicroVMTests: XCTestCase {
    private var root: URL!
    private var home: URL { root.appendingPathComponent("home", isDirectory: true) }
    private var repo: URL { root.appendingPathComponent("repo", isDirectory: true) }
    private var supply: URL { root.appendingPathComponent("agent-vm", isDirectory: true) }

    override func setUpWithError() throws {
        let made = FileManager.default.temporaryDirectory.appendingPathComponent("fd-agent-vm-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = URL(fileURLWithPath: try XCTUnwrap(realpath(made.path, nil).map { p in defer { free(p) }; return String(cString: p) }),
                   isDirectory: true)
        for dir in [home, repo, supply] { try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true) }
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    // MARK: - Choosing the runtime

    private let ready = AgentMicroVM.Ready(kernel: "/k", initfs: "/i", base: "/b", imageReference: "r")
    private func docker(_ a: AgentContainerRuntime.Availability?) -> () -> AgentContainerRuntime.Availability? { { a } }

    /// Case 1: the VM ready runs the turn there, Docker never asked.
    func testAReadyVMRunsTheTurn() {
        var asked = false
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .ready(ready), docker: { asked = true; return .ready(docker: "/d", image: "i") }), .vm(ready))
        XCTAssertFalse(asked, "Docker isn't asked when the VM runs")
    }

    /// Case 2: the VM is this Mac's runtime but not ready: refused, even with Docker ready.
    func testAVMThatIsThisMacsRuntimeButNotReadyRefusesEvenWithDockerReady() {
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .failing("still downloading"), docker: docker(.ready(docker: "/d", image: "i"))),
                       .refused("still downloading"))
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .failing("still downloading"), docker: docker(.absent("no docker"))),
                       .refused("still downloading"), "nor the sandbox")
    }

    /// Case 3: no VM on this Mac, Docker installed and answering: Docker.
    func testWithNoVMADockerThatAnswersRunsTheTurn() {
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .unsupported("macOS 15"), docker: docker(.ready(docker: "/d", image: "i"))),
                       .docker(docker: "/d", image: "i"))
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: nil, docker: docker(.ready(docker: "/d", image: "i"))), .docker(docker: "/d", image: "i"))
    }

    /// Case 4: no VM on this Mac, Docker installed but failing: refused (re-review 3 N-2b).
    func testWithNoVMAnInstalledDockerThatFailsRefuses() {
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .unsupported("macOS 15"), docker: docker(.failing("not answering"))),
                       .refused("not answering"))
    }

    /// Case 5: neither installed: stream C's sandbox, with why (F's rule, kept by stream H).
    func testWithNeitherRuntimeInstalledTheTurnRunsSandboxedWithTheReason() {
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .unsupported("macOS 15"), docker: docker(.absent("no docker"))),
                       .sandbox("no docker"))
        XCTAssertEqual(AgentRuntimeChoice.choose(vm: .unsupported("macOS 15"), docker: docker(nil)), .sandbox("macOS 15"))
    }

    // MARK: - Pins

    func testPinsAreDigestsAndADownloadIsCheckedAgainstItsPin() throws {
        XCTAssertTrue(AgentVMPins.isDigest(AgentVMPins.vminitDigest))
        XCTAssertFalse(AgentVMPins.isDigest(AgentVMPins.placeholder))
        XCTAssertFalse(AgentVMPins.isDigest("sha256:ABCDEF"))
        XCTAssertTrue(AgentVMPins.vminitRepository.hasSuffix("/vminit") && AgentVMPins.containerization == "0.54.0")
        let file = root.appendingPathComponent("kernel")
        try Data("not a kernel".utf8).write(to: file)
        let sha = try XCTUnwrap(AgentVMPins.sha256(of: file))
        XCTAssertTrue(AgentVMPins.isSHA256(sha), sha)
        XCTAssertTrue(AgentVMPins.verify(file, sha256: sha))
        XCTAssertTrue(AgentVMPins.verify(file, sha256: "sha256:" + sha))
        XCTAssertFalse(AgentVMPins.verify(file, sha256: String(repeating: "0", count: 64)), "a different file fails its pin")
        XCTAssertFalse(AgentVMPins.verify(file, sha256: AgentVMPins.placeholder), "a placeholder verifies nothing")
        XCTAssertFalse(AgentVMPins.verify(root.appendingPathComponent("missing"), sha256: sha))
    }

    /// Until the workflow has published, nothing is expected from the registry; a local
    /// layout and kernel (Debug) stand in, by their own digests.
    func testWhatASupplyMustHoldComesFromThePinsOrTheLocalOverrides() throws {
        if !AgentVMPins.published { XCTAssertNil(AgentVMPins.expected(local: nil)) }
        let layout = root.appendingPathComponent("layout")
        try FileManager.default.createDirectory(at: layout, withIntermediateDirectories: true)
        let digest = "sha256:" + String(repeating: "a", count: 64)
        try Data(#"{"schemaVersion":2,"manifests":[{"digest":"\#(digest)"}]}"#.utf8).write(to: layout.appendingPathComponent("index.json"))
        let kernel = root.appendingPathComponent("vmlinux")
        try Data("kernel".utf8).write(to: kernel)
        let expected = try XCTUnwrap(AgentVMPins.expected(local: .init(imageLayout: layout.path, kernel: kernel.path)))
        XCTAssertEqual(expected.imageDigest, digest)
        XCTAssertEqual(expected.kernelSHA256, AgentVMPins.sha256(of: kernel))
        XCTAssertEqual(expected.vminitDigest, AgentVMPins.vminitDigest)
        #if DEBUG
        XCTAssertEqual(AgentVMPins.Local.from(["FD_AGENT_IMAGE_LOCAL": layout.path])?.imageLayout, layout.path)
        #endif
        XCTAssertNil(AgentVMPins.Local.from([:]))
    }

    // MARK: - Availability

    private func helperScript() throws -> String {
        let path = root.appendingPathComponent("flightdeck-agent-vm").path
        try Data("#!/bin/sh\necho \"$@\" >> \(root.path)/helper-calls\n".utf8).write(to: URL(fileURLWithPath: path))
        chmod(path, 0o755)
        return path
    }

    private func local() throws -> AgentVMPins.Local {
        let layout = root.appendingPathComponent("layout")
        try FileManager.default.createDirectory(at: layout, withIntermediateDirectories: true)
        try Data(#"{"manifests":[{"digest":"sha256:\#(String(repeating: "b", count: 64))"}]}"#.utf8).write(to: layout.appendingPathComponent("index.json"))
        let kernel = root.appendingPathComponent("vmlinux")
        try Data("kernel".utf8).write(to: kernel)
        return .init(imageLayout: layout.path, kernel: kernel.path)
    }

    private func vm(helper: String?, local: AgentVMPins.Local?, supported: Bool = true,
                    login: AgentLogin = AgentLogin(keychain: { _ in nil })) -> AgentMicroVM {
        AgentMicroVM(root: supply, helper: helper, homesRoot: root.appendingPathComponent("homes"), login: login, local: local,
                     supported: { supported })
    }

    /// Writes a supply that holds what `local` expects.
    private func readySupply(_ local: AgentVMPins.Local) throws {
        let expected = try XCTUnwrap(AgentVMPins.expected(local: local))
        try FileManager.default.createDirectory(at: supply.appendingPathComponent("store"), withIntermediateDirectories: true)
        let initfs = AgentMicroVM.initfsName(vminitDigest: expected.vminitDigest)
        for name in ["vmlinux-x", "store/" + initfs, "agent-base-x.ext4"] { FileManager.default.createFile(atPath: supply.appendingPathComponent(name).path, contents: Data()) }
        try JSONEncoder().encode(AgentMicroVM.Manifest(expected: expected, kernel: "vmlinux-x", initfs: initfs, base: "agent-base-x.ext4", imageReference: "img"))
            .write(to: supply.appendingPathComponent("ready.json"))
    }

    func testTheVMIsNotThisMacsRuntimeBeforeMacOS26WithoutAHelperOrWithNothingPublished() throws {
        let helper = try helperScript()
        guard case .unsupported = vm(helper: helper, local: try local(), supported: false).availability() else { return XCTFail("before macOS 26") }
        guard case .unsupported = vm(helper: nil, local: try local()).availability() else { return XCTFail("no helper") }
        if !AgentVMPins.published {
            guard case .unsupported(let why) = vm(helper: helper, local: nil).availability() else { return XCTFail("nothing published") }
            XCTAssertTrue(why.contains("published"), why)
        }
    }

    func testAMissingSupplyStartsOnePrepareAndRefusesWithItsProgress() throws {
        let helper = try helperScript(), local = try local()
        let machine = vm(helper: helper, local: local)
        guard case .failing(let why) = machine.availability() else { return XCTFail("a supply not yet prepared refuses") }
        XCTAssertTrue(why.contains("Preparing the agent VM"), why)
        let calls = root.appendingPathComponent("helper-calls").path
        let deadline = Date().addingTimeInterval(10)
        while !FileManager.default.fileExists(atPath: calls), Date() < deadline { usleep(50_000) }
        let call = try String(contentsOfFile: calls, encoding: .utf8)
        XCTAssertEqual(call, "prepare \(supply.path) --image-local \(local.imageLayout!) --kernel-local \(local.kernel!)\n")
        // A second turn while it runs starts none and says where it stands.
        try JSONEncoder.withISODates.encode(AgentMicroVM.Status(state: .preparing, step: "downloading the Linux kernel", fraction: 0.4))
            .write(to: machine.statusFile)
        guard case .failing(let again) = machine.availability() else { return XCTFail() }
        XCTAssertTrue(again.contains("Preparing the agent VM: downloading the Linux kernel… 40%"), again)
        XCTAssertEqual(try String(contentsOfFile: calls, encoding: .utf8).split(separator: "\n").count, 1, "one prepare at a time")
    }

    func testAPreparedSupplyIsReadyAndOneForOtherPinsIsNot() throws {
        let local = try local()
        try readySupply(local)
        guard case .ready(let ready) = vm(helper: try helperScript(), local: local).availability() else { return XCTFail("ready") }
        XCTAssertEqual(ready.kernel, supply.appendingPathComponent("vmlinux-x").path)
        XCTAssertEqual(ready.initfs, supply.appendingPathComponent("store/initfs-ab76bf71fbedcbf6.ext4").path, "keyed to the vminit pin")
        XCTAssertEqual(ready.imageReference, "img")
        try Data("another kernel".utf8).write(to: URL(fileURLWithPath: local.kernel!))
        guard case .failing = vm(helper: try helperScript(), local: local).availability() else {
            return XCTFail("a supply for another kernel is not this one: it is prepared again")
        }
    }

    /// Review H-3: the init filesystem is keyed to the vminit pin it was built from. A supply whose
    /// initfs came from another pin (an older Containerization) is not ready, so it is rebuilt.
    func testAnInitFilesystemFromAnotherPinIsNotUsed() throws {
        let local = try local()
        try readySupply(local)
        let expected = try XCTUnwrap(AgentVMPins.expected(local: local))
        let stale = "initfs-" + String(repeating: "0", count: 16) + ".ext4"
        FileManager.default.createFile(atPath: supply.appendingPathComponent("store/" + stale).path, contents: Data())
        try JSONEncoder().encode(AgentMicroVM.Manifest(expected: expected, kernel: "vmlinux-x", initfs: stale, base: "agent-base-x.ext4", imageReference: "img"))
            .write(to: supply.appendingPathComponent("ready.json"))
        guard case .failing = vm(helper: try helperScript(), local: local).availability() else {
            return XCTFail("an initfs from another pin must not be booted")
        }
        // A manifest from before the initfs was keyed (no `initfs` field) is not ready either.
        try Data(#"{"expected":\#(String(decoding: try JSONEncoder().encode(expected), as: UTF8.self)),"kernel":"vmlinux-x","base":"agent-base-x.ext4","imageReference":"img"}"#.utf8)
            .write(to: supply.appendingPathComponent("ready.json"))
        try? FileManager.default.removeItem(at: supply.appendingPathComponent("status.json"))
        guard case .failing = vm(helper: try helperScript(), local: local).availability() else { return XCTFail("a legacy manifest is prepared again") }
        XCTAssertEqual(AgentMicroVM.initfsName(vminitDigest: "sha256:" + String(repeating: "c", count: 64)), "initfs-cccccccccccccccc.ext4")
    }

    func testTheStatusReadsAsProgress() {
        typealias S = AgentMicroVM.Status
        XCTAssertEqual(S(state: .preparing).label, "Preparing the agent VM…")
        XCTAssertEqual(S(state: .preparing, step: "unpacking the agent image", fraction: 0.5).label, "Preparing the agent VM: unpacking the agent image… 50%")
        XCTAssertEqual(S(state: .failed, why: "the kernel didn't match its pin").label, "The agent VM could not be prepared: the kernel didn't match its pin")
        XCTAssertNil(S(state: .ready).label)
    }

    // MARK: - The launch

    func testAVMTurnRunsTheHelperWithASpecThatHoldsNoSecret() async throws {
        let local = try local()
        try readySupply(local)
        let grokHome = home.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data(#"{"decoy":{"key":"DECOY-KEY-1","expires_at":"2099-01-01T00:00:00.000000Z"}}"#.utf8).write(to: grokHome.appendingPathComponent("auth.json"))
        let draft = root.appendingPathComponent("draft", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        let helper = try helperScript()
        let machine = vm(helper: helper, local: local, login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), microVM: machine)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        let launch = try await sandbox.confine(("grok", ["-p", "hi"], []),
                                               environment: ["PATH": "/usr/bin:/bin", "GROK_HOME": grokHome.path, "NPM_TOKEN": "DECOY-ENV"],
                                               cwd: repo, policy: AgentSandboxPolicy(readable: [repo], writable: [draft]))
        XCTAssertEqual(launch.confinement, .vm)
        XCTAssertEqual(launch.executable, helper)
        XCTAssertEqual(launch.arguments.first, "run")
        let specFile = try XCTUnwrap(launch.arguments.last)
        let data = try Data(contentsOf: URL(fileURLWithPath: specFile))
        let text = String(decoding: data, as: UTF8.self)
        XCTAssertFalse(text.contains("DECOY-KEY-1") || text.contains("DECOY-ENV"), "no secret in the spec: \(text)")
        XCTAssertFalse(launch.environment.values.joined().contains("DECOY"))
        let spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: data)
        XCTAssertEqual(spec.cpus, 8); XCTAssertEqual(spec.memoryMiB, 2048)
        XCTAssertTrue(spec.shares.contains(.init(source: repo.path, target: repo.path, readOnly: true)), "the repo, read-only at its Mac path")
        XCTAssertTrue(spec.shares.contains(.init(source: draft.path, target: draft.path, readOnly: false)))
        XCTAssertEqual(spec.shares.filter { !$0.readOnly }.map(\.target).filter { $0 != draft.path && $0 != "/run/fd-out" }.count, 1,
                       "the writable shares: the draft, the scratch and the sessions' way out, nothing else")
        XCTAssertFalse(spec.shares.contains { $0.source == home.path || $0.source == grokHome.path }, "no home is shared")
        XCTAssertEqual(spec.environment["HOME"], "/home/agent")
        XCTAssertEqual(spec.environment["GROK_CLI_CHAT_PROXY_BASE_URL"], "http://fd-proxy:8080/v1")
        XCTAssertNil(spec.environment["NPM_TOKEN"])
        XCTAssertEqual(Array(spec.command.prefix(5)), ["timeout", "-k", "10", "10800", "grok"])
        let proxy = try XCTUnwrap(spec.proxy)
        XCTAssertEqual(proxy.upstream, "cli-chat-proxy.grok.com")
        XCTAssertEqual(proxy.allowedPaths, AgentLogin.allowedPaths[.grok])
        XCTAssertFalse(proxy.tls)
        XCTAssertNil(proxy.upgradePaths, "grok never tunnels")
        let tokenFile = try XCTUnwrap(proxy.tokenFile)
        XCTAssertEqual(try String(contentsOfFile: tokenFile, encoding: .utf8), "DECOY-KEY-1")
        var info = stat()
        XCTAssertEqual(stat(tokenFile, &info), 0); XCTAssertEqual(info.st_mode & 0o777, 0o600)
        let seed = try XCTUnwrap(spec.shares.first { $0.target == "/run/fd-seed" })
        let placeholder = try String(contentsOfFile: seed.source + "/.grok/auth.json", encoding: .utf8)
        XCTAssertFalse(placeholder.contains("DECOY"), placeholder)

        // After the turn: the sessions it wrote go to the store; every turn folder is gone.
        let out = try XCTUnwrap(spec.shares.first { $0.target == "/run/fd-out" })
        try FileManager.default.createDirectory(atPath: out.source + "/.grok/sessions/s", withIntermediateDirectories: true)
        try Data("{}".utf8).write(to: URL(fileURLWithPath: out.source + "/.grok/sessions/s/a.jsonl"))
        try Data("x".utf8).write(to: URL(fileURLWithPath: out.source + "/.grok/config.toml"))
        launch.cleanup()
        for path in [tokenFile, seed.source, out.source, specFile] { XCTAssertFalse(FileManager.default.fileExists(atPath: path), path) }
        let stored = try FileManager.default.subpathsOfDirectory(atPath: root.appendingPathComponent("homes").path)
        XCTAssertTrue(stored.contains { $0.hasSuffix(".grok/sessions/s/a.jsonl") }, "\(stored)")
        XCTAssertFalse(stored.contains { $0.hasSuffix("config.toml") }, "only transcripts come out")
    }

    /// Found live (2026-11-25, intake 8FCFB300, round refine-1-reviewer): a round seat writes its
    /// `schema.json` into `runs/<name>/`, which its `readableDirs` (the plan's folder, `work`) do
    /// not cover, so codex's `--output-schema` file was missing inside the VM.
    func testARoundSeatsVMTurnSharesTheFolderOfItsOwnSchemaFile() async throws {
        let local = try local()
        try readySupply(local)
        let helper = try helperScript()
        let machine = vm(helper: helper, local: local, login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), microVM: machine)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        let grokHome = home.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data(#"{"decoy":{"key":"DECOY-KEY-1","expires_at":"2099-01-01T00:00:00.000000Z"}}"#.utf8).write(to: grokHome.appendingPathComponent("auth.json"))
        let intake = NSHomeDirectory() + "/Library/Application Support/Flight Deck/intakes/\(UUID().uuidString)"
        let plan = URL(fileURLWithPath: intake + "/plan", isDirectory: true)
        let work = URL(fileURLWithPath: intake + "/work", isDirectory: true)
        let run = intake + "/runs/refine-1-reviewer"
        let request = HeadlessRequest(agent: .codex, model: "m", effort: "e", cwd: repo, readableDirs: [plan, work],
                                      prompt: "p", schemaFile: URL(fileURLWithPath: run + "/schema.json"), schemaJSON: "{}",
                                      resumeSessionID: nil)
        let policy = AgentSandboxPolicy(request)
        XCTAssertEqual(policy.readable.map(\.path), [repo.path, plan.path, work.path, run])
        XCTAssertTrue(policy.namedFolders.isEmpty, "Flight Deck's own folder, not one a person named")
        let launch = try await sandbox.confine(("grok", ["-p", "hi"], []), environment: ["PATH": "/usr/bin:/bin", "GROK_HOME": grokHome.path],
                                               cwd: repo, policy: policy)
        defer { launch.cleanup() }
        let spec = try JSONDecoder().decode(AgentVMTurnSpec.self,
                                            from: Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(launch.arguments.last))))
        XCTAssertTrue(spec.shares.contains(.init(source: run, target: run, readOnly: true)),
                      "the run folder holding schema.json, read-only at its Mac path: \(spec.shares)")
    }

    func testAPolicyFromARequestWhoseSchemaIsAlreadyReadableAddsNothing() {
        let triage = URL(fileURLWithPath: "/w/intakes/1/triage", isDirectory: true)
        let request = HeadlessRequest(agent: .codex, model: "m", effort: "e", cwd: repo, readableDirs: [triage],
                                      prompt: "p", schemaFile: triage.appendingPathComponent("schema.json"), schemaJSON: "{}",
                                      resumeSessionID: nil)
        XCTAssertEqual(AgentSandboxPolicy(request).readable, [repo, triage])
    }

    /// Found live (2026-11-25, intake 8FCFB300): the VM dropped the seat's own triage folder, which
    /// lives in Flight Deck's data and so under the deny list, and codex's `--output-schema` file
    /// was missing inside. Only a folder a person named is judged by the deny list.
    func testAVMTurnSharesTheSeatsOwnIntakeFolderButNotANamedDeniedOne() async throws {
        let local = try local()
        try readySupply(local)
        let helper = try helperScript()
        let machine = vm(helper: helper, local: local, login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), microVM: machine)
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        let grokHome = home.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data(#"{"decoy":{"key":"DECOY-KEY-1","expires_at":"2099-01-01T00:00:00.000000Z"}}"#.utf8).write(to: grokHome.appendingPathComponent("auth.json"))
        let env = ["PATH": "/usr/bin:/bin", "GROK_HOME": grokHome.path]
        let triage = NSHomeDirectory() + "/Library/Application Support/Flight Deck/intakes/\(UUID().uuidString)/triage"
        let keys = URL(fileURLWithPath: NSHomeDirectory() + "/.ssh", isDirectory: true)
        let policy = AgentSandboxPolicy(readable: [repo, URL(fileURLWithPath: triage, isDirectory: true)], namedFolders: [])
        let launch = try await sandbox.confine(("grok", ["-p", "hi"], []), environment: env, cwd: repo, policy: policy)
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .vm)
        let specFile = try XCTUnwrap(launch.arguments.last)
        let spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: Data(contentsOf: URL(fileURLWithPath: specFile)))
        XCTAssertTrue(spec.shares.contains(.init(source: triage, target: triage, readOnly: true)),
                      "the seat's own triage folder, read-only at its Mac path: \(spec.shares)")

        let named = AgentSandboxPolicy(readable: [repo, keys], namedFolders: [keys])
        do {
            let refused = try await sandbox.confine(("grok", ["-p", "hi"], []), environment: env, cwd: repo, policy: named)
            defer { refused.cleanup() }
            let refusedSpec = try JSONDecoder().decode(AgentVMTurnSpec.self,
                                                       from: Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(refused.arguments.last))))
            XCTAssertFalse(refusedSpec.shares.contains { $0.source.contains("/.ssh") }, "a named denied folder is never shared")
        } catch {
            // Refusing the turn outright is as good: the folder is never shared.
        }
    }

    func testCodexsTurnGetsTheGuestsTLSListener() async throws {
        let local = try local()
        try readySupply(local)
        let codexHome = home.appendingPathComponent(".codex", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
        let claims = Data(#"{"exp":4102444800}"#.utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
        try Data(#"{"tokens":{"access_token":"x.\#(claims).DECOY","account_id":"a"}}"#.utf8).write(to: codexHome.appendingPathComponent("auth.json"))
        let machine = vm(helper: try helperScript(), local: local, login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        let launch = try await AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), microVM: machine)
            .confine(("codex", ["exec", "hi"], []), environment: ["PATH": "/usr/bin:/bin", "CODEX_HOME": codexHome.path],
                     cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        let spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(launch.arguments.last))))
        XCTAssertEqual(spec.proxy?.tls, true)
        XCTAssertEqual(spec.proxy?.upgradePaths, ["^/backend-api/codex/responses$"], "codex's websocket, and nothing else, may tunnel")
        XCTAssertEqual(spec.environment["SSL_CERT_FILE"], "/tmp/fd-ca-bundle.pem")
        let setup = AgentMicroVM.guestSetup(spec)
        XCTAssertTrue(setup.contains("listen 127.0.0.1:8443 ssl"), setup)
        XCTAssertTrue(setup.contains("$FD_TLS_CA") && setup.contains("$FD_TLS_KEY"), "the certificate comes from the setup's environment")
    }

    /// Stream I: an opencode turn on the user's local model. The helper's proxy gets the loopback
    /// upstream and no token; the agent gets the provider pointed at the proxy and no TLS listener.
    func testAnOpenCodeTurnOnALocalModelGetsTheLoopbackUpstreamAndNoToken() async throws {
        let local = try local()
        try readySupply(local)
        let model = try XCTUnwrap(LocalModelListener())
        defer { model.stop() }
        let config = home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"http://localhost:\#(model.port)/v1","apiKey":"DECOY-LOCAL"},"models":{"llama3.2:latest":{}}}}}"#.utf8)
            .write(to: config.appendingPathComponent("opencode.json"))
        let machine = vm(helper: try helperScript(), local: local, login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        try FileManager.default.createDirectory(at: root.appendingPathComponent("tmp"), withIntermediateDirectories: true)
        let sandbox = AgentSandbox(userHome: home, tempRoot: root.appendingPathComponent("tmp"), microVM: machine)
        let launch = try await sandbox.confine(("opencode", ["run", "-m", "ollama/llama3.2:latest", "--", "hi"], []),
                                               environment: ["PATH": "/usr/bin:/bin"], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .vm, "the header label is unchanged")
        let data = try Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(launch.arguments.last)))
        XCTAssertFalse(String(decoding: data, as: UTF8.self).contains("DECOY"))
        let spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: data)
        let proxy = try XCTUnwrap(spec.proxy)
        XCTAssertEqual(proxy.upstream, "127.0.0.1")
        XCTAssertEqual(proxy.local?.url, "http://localhost:\(model.port)/v1")
        XCTAssertEqual(proxy.local?.models, ["llama3.2:latest"])
        XCTAssertEqual(proxy.allowedPaths, ["POST ^/v1/chat/completions$", "GET ^/v1/models$"])
        XCTAssertNil(proxy.tokenFile, "the local model gets no credential")
        XCTAssertFalse(proxy.tls)
        XCTAssertTrue(try XCTUnwrap(spec.environment["OPENCODE_CONFIG_CONTENT"]).contains(#""baseURL":"http://fd-proxy:8080/v1""#))
        // The helper's proxy, built from the spec as the helper builds it, goes to the local port in plain HTTP.
        let rules = try AgentProxyRules(AgentProxyPlan(upstream: proxy.upstream, token: nil, allowedPaths: proxy.allowedPaths, local: proxy.local))
        let built = AgentLoginProxy(socketPath: "/tmp/unused.sock", rules: rules)
        XCTAssertEqual(built.port, model.port); XCTAssertFalse(built.tls)

        // The model down: refused, naming the URL; never another runtime or unconfined.
        let down = closedLoopbackPort()
        try Data(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"http://localhost:\#(down)/v1"},"models":{"llama3.2:latest":{}}}}}"#.utf8)
            .write(to: config.appendingPathComponent("opencode.json"))
        do {
            let refused = try await sandbox.confine(("opencode", ["run", "-m", "ollama/llama3.2:latest", "--", "hi"], []),
                                                    environment: ["PATH": "/usr/bin:/bin"], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
            refused.cleanup()
            XCTFail("a local model that is down refuses the turn")
        } catch {
            guard case .localModelUnavailable(let why) = error else { return XCTFail("\(error)") }
            XCTAssertTrue(why.contains("http://localhost:\(down)/v1") && why.contains("not answering"), why)
            XCTAssertTrue(error.action(for: "opencode").contains("local model"), error.action(for: "opencode"))
        }
    }

    func testAVMThatIsStillPreparingRefusesTheAgentEvenWithDockerReady() async throws {
        let machine = vm(helper: try helperScript(), local: try local())
        let sandbox = AgentSandbox(userHome: home, tempRoot: root, container: AgentContainer(runtime: AgentContainerRuntime(docker: "/bin/echo", sockets: [])),
                                   microVM: machine)
        var why = ""
        do {
            let launch = try await sandbox.confine(("sh", ["-c", "true"], []), environment: ["PATH": "/bin"], cwd: repo,
                                                   policy: AgentSandboxPolicy(readable: [repo]))
            launch.cleanup()
            XCTFail("ran \(launch.confinement.label)")
        } catch {
            why = "\(error)"
        }
        XCTAssertTrue(why.contains("Preparing the agent VM"), why)
    }

    /// Case 5 through the real launch: a Mac whose VM isn't usable and with no Docker runs the
    /// agent in the sandbox, the reason on the launch.
    func testWithNoVMAndNoDockerTheLaunchIsSandboxedAndSaysWhy() async throws {
        let machine = vm(helper: try helperScript(), local: try local(), supported: false)
        let sandbox = AgentSandbox(userHome: home, tempRoot: root,
                                   container: AgentContainer(runtime: AgentContainerRuntime(docker: root.appendingPathComponent("no-docker").path, sockets: [])),
                                   microVM: machine)
        let launch = try await sandbox.confine(("sh", ["-c", "true"], []), environment: ["PATH": "/bin:/usr/bin"], cwd: repo,
                                               policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .sandbox)
        XCTAssertEqual(launch.executable, AgentSandbox.defaultExecPath)
        XCTAssertEqual(launch.confinementNote, "no container runtime (docker or OrbStack) is installed")
    }

    func testTheGuestSetupResolvesTheProxyLinksNamedPathsAndSeedsAsTheAgent() {
        let spec = AgentVMTurnSpec(root: "/r", kernel: "/k", initfs: "/i", base: "/b", imageReference: "img", cpus: 8, memoryMiB: 2048,
                                   shares: [], links: ["/var/folders/x/T/s": "/private/var/folders/x/T/s"], seed: "/run/fd-seed",
                                   out: "/run/fd-out",
                                   proxy: .init(upstream: "api.anthropic.com", allowedPaths: ["ANY ^/v1/messages$"], tokenFile: "/private/tmp/fd-agent-x-login/token", tls: false),
                                   cwd: "/w", environment: [:], command: ["claude"], sessionPaths: [".claude/projects/x"], rootProbe: nil)
        let setup = AgentMicroVM.guestSetup(spec)
        XCTAssertTrue(setup.contains("echo '127.0.0.1 fd-proxy' >> /etc/hosts"))
        XCTAssertTrue(setup.contains("proxy_pass http://unix:/run/fd-proxy.sock;"), "the forwarder's one upstream is the relayed socket")
        XCTAssertFalse(setup.contains("8443"), "no TLS listener for a CLI that doesn't need one")
        XCTAssertTrue(setup.contains("ln -sfn '/private/var/folders/x/T/s' '/var/folders/x/T/s'"))
        XCTAssertTrue(setup.contains("as_agent cp -R --no-dereference --no-preserve=ownership '/run/fd-seed'/. /home/agent/"))
        XCTAssertFalse(setup.contains("fd-agent-x-login"), "the token file is the host's alone")
        XCTAssertTrue(AgentMicroVM.sessionsOut(spec).contains("! -L \"$HOME/$root\""), "a linked session folder is not copied out")
    }

    // MARK: - The three runtimes alike (final review W-1, W-2, W-3)

    private func grokVMTurn(resume: String?, readable extra: [URL] = [], writable: [URL] = []) async throws -> (AgentLaunch, AgentVMTurnSpec, URL) {
        let local = try local()
        try readySupply(local)
        let grokHome = home.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data(#"{"decoy":{"key":"DECOY-KEY-2","expires_at":"2099-01-01T00:00:00.000000Z"}}"#.utf8).write(to: grokHome.appendingPathComponent("auth.json"))
        let machine = vm(helper: try helperScript(), local: local, login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        let temp = root.appendingPathComponent("tmp")
        try FileManager.default.createDirectory(at: temp, withIntermediateDirectories: true)
        let environment = ["PATH": "/usr/bin:/bin", "GROK_HOME": grokHome.path]
        let store = root.appendingPathComponent("homes").appendingPathComponent(
            AgentContainer.homeKey(agent: .grok, environment: environment, project: repo.path), isDirectory: true)
        let launch = try await AgentSandbox(userHome: home, tempRoot: temp, microVM: machine)
            .confine(("grok", ["-p", "hi"], []), environment: environment, cwd: repo,
                     policy: AgentSandboxPolicy(readable: [repo] + extra, writable: writable, resumeSessionID: resume))
        let spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: Data(contentsOf: URL(fileURLWithPath: try XCTUnwrap(launch.arguments.last))))
        return (launch, spec, store)
    }

    /// W-1: a VM turn's folders carry the runner's owner marker, written first and removed last,
    /// so the sweep removes them only once the runner is gone, never by age.
    func testAVMTurnsFoldersCarryTheRunnersOwnerMarker() async throws {
        let (launch, spec, _) = try await grokVMTurn(resume: nil)
        let scratch = try XCTUnwrap(launch.scratch)
        let owner = scratch.deletingLastPathComponent().appendingPathComponent(scratch.lastPathComponent + "-owner")
        let marker = try String(contentsOf: owner, encoding: .utf8)
        XCTAssertTrue(marker.hasPrefix("\(getpid()):"), marker)
        let seed = try XCTUnwrap(spec.shares.first { $0.target == "/run/fd-seed" }).source
        // An old turn of this live runner stays through a sweep.
        let old = Date().addingTimeInterval(-7200)
        try FileManager.default.setAttributes([.modificationDate: old], ofItemAtPath: seed)
        AgentMicroVM.sweep(root: supply, tempRoot: root.appendingPathComponent("tmp"))
        XCTAssertTrue(FileManager.default.fileExists(atPath: seed), "a live runner's turn is never swept, however old")
        launch.cleanup()
        XCTAssertFalse(FileManager.default.fileExists(atPath: owner.path), "the marker goes with the folders")
        XCTAssertFalse(FileManager.default.fileExists(atPath: seed))

        // A dead runner's VM turn folders go at the sweep.
        let temp = root.appendingPathComponent("tmp")
        let dead = temp.appendingPathComponent("fd-agent-DEAD-seed", isDirectory: true)
        try FileManager.default.createDirectory(at: dead, withIntermediateDirectories: true)
        try Data("999991:1".utf8).write(to: temp.appendingPathComponent("fd-agent-DEAD-owner"))
        AgentMicroVM.sweep(root: supply, tempRoot: temp)
        XCTAssertFalse(FileManager.default.fileExists(atPath: dead.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: temp.appendingPathComponent("fd-agent-DEAD-owner").path))
    }

    /// W-2: the VM's fresh home is seeded with the resumed session only (and files every session
    /// shares), and only the files the turn changed or made go back to the store.
    func testAVMTurnSeedsTheResumedSessionAndMergesBackOnlyWhatItChanged() async throws {
        let environment = ["PATH": "/usr/bin:/bin", "GROK_HOME": home.appendingPathComponent(".grok").path]
        let store = root.appendingPathComponent("homes").appendingPathComponent(
            AgentContainer.homeKey(agent: .grok, environment: environment, project: repo.path), isDirectory: true)
        let fm = FileManager.default
        for (session, text) in [("A", "a0"), ("B", "b0")] {
            let folder = store.appendingPathComponent(".grok/sessions/p/\(session)")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("s.jsonl"))
        }
        let (launch, spec, sameStore) = try await grokVMTurn(resume: "A")
        XCTAssertEqual(sameStore, store)
        let seed = try XCTUnwrap(spec.shares.first { $0.target == "/run/fd-seed" }).source
        XCTAssertTrue(fm.fileExists(atPath: seed + "/.grok/sessions/p/A/s.jsonl"), "the resumed session is seeded")
        XCTAssertFalse(fm.fileExists(atPath: seed + "/.grok/sessions/p/B/s.jsonl"), "another session is not")
        // The turn: A changed, a new session C, and B's seed-less copy rewritten to its old bytes elsewhere.
        let out = try XCTUnwrap(spec.shares.first { $0.target == "/run/fd-out" }).source
        for (session, text) in [("A", "a1"), ("C", "c1")] {
            let folder = URL(fileURLWithPath: out + "/.grok/sessions/p/\(session)")
            try fm.createDirectory(at: folder, withIntermediateDirectories: true)
            try Data(text.utf8).write(to: folder.appendingPathComponent("s.jsonl"))
        }
        // Meanwhile another turn wrote B.
        try Data("b-other".utf8).write(to: store.appendingPathComponent(".grok/sessions/p/B/s.jsonl"))
        launch.cleanup()
        func stored(_ s: String) -> String? { try? String(contentsOf: store.appendingPathComponent(".grok/sessions/p/\(s)/s.jsonl"), encoding: .utf8) }
        XCTAssertEqual(stored("A"), "a1")
        XCTAssertEqual(stored("C"), "c1")
        XCTAssertEqual(stored("B"), "b-other", "a session the turn didn't touch is never written back")
    }

    /// W-3: a thread turn's `<intake>/visuals/` (readable in its policy) is shared read-only.
    func testTheIntakesVisualsAreSharedReadOnly() async throws {
        let visuals = root.appendingPathComponent("intake/visuals", isDirectory: true)
        let draft = root.appendingPathComponent("intake/visuals/v/draft-1", isDirectory: true)
        try FileManager.default.createDirectory(at: draft, withIntermediateDirectories: true)
        let (launch, spec, _) = try await grokVMTurn(resume: nil, readable: [visuals], writable: [draft])
        defer { launch.cleanup() }
        XCTAssertTrue(spec.shares.contains(.init(source: visuals.path, target: visuals.path, readOnly: true)), "\(spec.shares)")
        XCTAssertTrue(spec.shares.contains(.init(source: draft.path, target: draft.path, readOnly: false)), "the draft inside stays writable")
    }

    // MARK: - The sweep

    func testTheSweepRemovesWhatAStoppedVMLeftAndNothingElse() throws {
        let fm = FileManager.default
        let turns = supply.appendingPathComponent("turns"), containers = supply.appendingPathComponent("store/containers")
        let temp = root.appendingPathComponent("tmp")
        for d in [turns, containers, temp] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        let dead: Int32 = 999_991, live = getpid()
        let gone = [turns.appendingPathComponent("fdvm-\(dead)-aaaa0000.ext4"), containers.appendingPathComponent("fdvm-\(dead)-aaaa0000"),
                    temp.appendingPathComponent("fdvm-\(dead)-aaaa0000.sock")]
        let kept = [turns.appendingPathComponent("fdvm-\(live)-bbbb0000.ext4"), containers.appendingPathComponent("fdvm-\(live)-bbbb0000"),
                    temp.appendingPathComponent("fdvm-\(live)-bbbb0000.sock"), turns.appendingPathComponent("someone-else.ext4"),
                    temp.appendingPathComponent("fdvm-notapid-x.sock")]
        for url in gone + kept {
            if url.pathExtension.isEmpty { try fm.createDirectory(at: url, withIntermediateDirectories: true) } else { fm.createFile(atPath: url.path, contents: Data()) }
        }
        try fm.createSymbolicLink(at: containers.appendingPathComponent("fdvm-\(dead)-aaaa0000/link"), withDestinationURL: home)
        AgentMicroVM.sweep(root: supply, tempRoot: temp, alive: { $0 == live })
        for url in gone { XCTAssertFalse(fm.fileExists(atPath: url.path), url.lastPathComponent) }
        for url in kept { XCTAssertTrue(fm.fileExists(atPath: url.path), url.lastPathComponent) }
        XCTAssertTrue(fm.fileExists(atPath: home.path), "a link inside is removed, never followed")
        XCTAssertTrue(AgentMicroVM.vmID(pid: 42).hasPrefix("fdvm-42-"))
    }

    // MARK: - The record

    func testAVMTurnIsRecordedAndAnUnknownConfinementReadsAsNone() throws {
        XCTAssertEqual(AgentConfinement.vm.label, "in a VM")
        XCTAssertEqual(String(decoding: try JSONEncoder().encode(AgentConfinement.vm), as: UTF8.self), "\"vm\"")
        let run = try IntakeJSON.decoder.decode(RunRecord.self, from: Data(#"{"started":"2026-11-01T00:00:00Z","confinement":"vm"}"#.utf8))
        XCTAssertEqual(run.confinement, .vm)
        let later = try IntakeJSON.decoder.decode(RunRecord.self, from: Data(#"{"started":"2026-11-01T00:00:00Z","confinement":"pod"}"#.utf8))
        XCTAssertNil(later.confinement, "a later build's runtime never fails the record")
    }
}
