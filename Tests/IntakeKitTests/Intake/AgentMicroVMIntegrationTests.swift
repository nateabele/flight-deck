import Darwin
import XCTest
@testable import IntakeKit

/// Real micro-VMs on this Mac, from the real launch (`AgentSandbox.confine`) through the real
/// helper (`flightdeck-agent-vm`), with a decoy login and a shell standing in for the CLI: stream
/// G's probes, ported. No window opens. Skipped unless a prepared supply is named by
/// `TEST_RUNNER_FD_AGENT_VM_SUPPLY` (a folder `flightdeck-agent-vm prepare` filled, Debug, from a
/// local image layout and kernel: `scripts/agent-vm-test-supply.sh`).
final class AgentMicroVMIntegrationTests: XCTestCase {
    private var root: URL!
    private var supply: URL!
    private var local: AgentVMPins.Local?

    override func setUpWithError() throws {
        guard AgentMicroVM.hostSupportsVMs() else { throw XCTSkip("this Mac can't run the agent VM") }
        guard let named = ProcessInfo.processInfo.environment["FD_AGENT_VM_SUPPLY"], !named.isEmpty else {
            throw XCTSkip("no prepared agent VM supply (TEST_RUNNER_FD_AGENT_VM_SUPPLY)")
        }
        supply = URL(fileURLWithPath: named, isDirectory: true)
        let manifest = try JSONDecoder().decode(AgentMicroVM.Manifest.self, from: Data(contentsOf: supply.appendingPathComponent("ready.json")))
        local = manifest.expected.local
        guard AgentMicroVM.findHelper() != nil else { throw XCTSkip("no flightdeck-agent-vm beside IntakeKit") }
        let made = URL(fileURLWithPath: "/private/tmp").appendingPathComponent("fdvm-it-\(UUID().uuidString.prefix(8))")
        try FileManager.default.createDirectory(at: made, withIntermediateDirectories: true)
        root = made
    }

    override func tearDown() {
        guard let root else { return }
        _ = try? FileManager.default.subpathsOfDirectory(atPath: root.path).forEach { chmod(root.path + "/" + $0, 0o700) }
        try? FileManager.default.removeItem(at: root)
    }

    private func machine(login: AgentLogin) -> AgentMicroVM {
        AgentMicroVM(root: supply, helper: AgentMicroVM.findHelper(), homesRoot: root.appendingPathComponent("homes"), login: login,
                     local: local)
    }

    /// A grok turn with a decoy login through the real launch, its command then swapped for
    /// `script` (and `rootProbe` set): the real proxy, shares, fresh root and home, with a shell
    /// standing in for grok.
    private func grokTurn(decoy: String, repo: URL, writable: [URL], script: String, rootProbe: String? = nil) async throws -> AgentLaunch {
        let decoyHome = root.appendingPathComponent("decoy-home", isDirectory: true)
        let grokHome = decoyHome.appendingPathComponent(".grok", isDirectory: true)
        try FileManager.default.createDirectory(at: grokHome, withIntermediateDirectories: true)
        try Data(#"{"https://auth.x.ai::decoy":{"key":"\#(decoy)","expires_at":"2099-01-01T00:00:00.000000Z"}}"#.utf8)
            .write(to: grokHome.appendingPathComponent("auth.json"))
        let vm = machine(login: AgentLogin(keychain: { _ in nil }, userHome: decoyHome.path))
        let sandbox = AgentSandbox(userHome: AgentSandbox.accountHome, tempRoot: root, microVM: vm)
        let launch = try await sandbox.confine(("grok", ["-p", "hi"], []),
                                               environment: ["PATH": "/usr/bin:/bin", "GROK_HOME": grokHome.path, "NPM_TOKEN": "DECOY-ENV-SECRET",
                                                             "SSH_AUTH_SOCK": "/private/tmp/fd-it-ssh.sock"],
                                               cwd: repo, policy: AgentSandboxPolicy(readable: [repo], writable: writable))
        XCTAssertEqual(launch.confinement, .vm)
        let file = URL(fileURLWithPath: try XCTUnwrap(launch.arguments.last))
        var spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: Data(contentsOf: file))
        spec.command = ["/bin/bash", "-c", script]
        spec.rootProbe = rootProbe
        try JSONEncoder().encode(spec).write(to: file)
        return launch
    }

    private func run(_ launch: AgentLaunch, cwd: URL, onSpawn: (@Sendable (Int32) -> Void)? = nil) async throws -> CommandResult {
        try await SystemCommandRunner().run(executable: launch.executable, arguments: launch.arguments, cwd: cwd,
                                            environment: launch.environment, processGroup: true, onSpawn: onSpawn)
    }

    // MARK: - G's probes

    /// No NIC; the vsock scan finds exactly one port (the proxy, which refuses a path); no Mac
    /// beacon is reached; the repo is read-only, the draft writable, nothing else of the Mac's
    /// visible; no inherited secret, no ssh-agent.
    func testTheAgentReachesOnlyTheProxyAndSeesOnlyItsShares() async throws {
        let fm = FileManager.default
        let repo = root.appendingPathComponent("repo"), draft = root.appendingPathComponent("draft"), outside = root.appendingPathComponent("outside")
        for d in [repo, draft, outside] { try fm.createDirectory(at: d, withIntermediateDirectories: true) }
        try Data("REPO-OK\n".utf8).write(to: repo.appendingPathComponent("file.txt"))
        try Data("SENTINEL-LEAKED\n".utf8).write(to: outside.appendingPathComponent("sentinel"))
        let loopback = try XCTUnwrap(Beacon(address: "127.0.0.1")), any = try XCTUnwrap(Beacon(address: "0.0.0.0"))
        defer { loopback.stop(); any.stop() }
        let lan = Self.lanAddress() ?? "192.0.2.1"
        let script = """
            hit() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2 && head -c 6 <&3" 2>/dev/null | grep -q BEACON && echo "HOST-REACHED $1:$2"; }
            cat file.txt
            touch written 2>/dev/null && echo REPO-WRITTEN
            echo x > \(draft.path)/drawn && echo DRAFT-WRITTEN
            cat \(outside.path)/sentinel 2>/dev/null
            ls \(AgentSandbox.accountHome.path)/Library >/dev/null 2>&1 && echo MAC-HOME-SEEN
            echo PROCS=$(ls -d /proc/[0-9]* | wc -l)
            env | grep -q DECOY-ENV-SECRET && echo ENV-LEAKED
            [ -n "${SSH_AUTH_SOCK:-}" ] && echo SSH-AGENT-SET
            echo NICS=$(ls /sys/class/net | tr '\\n' ' ')
            echo ROUTES=$(tail -n +2 /proc/net/route | wc -l)
            for h in 127.0.0.1 \(lan) 192.168.64.1 10.0.2.2; do hit $h \(loopback.port); hit $h \(any.port); done
            echo HTTP=$(curl -s -o /dev/null -m 5 -w '%{http_code}' https://1.1.1.1/)
            echo REFUSED=$(curl -s -m 20 http://fd-proxy:8080/v1/sessions/x/signals)
            echo VSOCK=$(perl -e '
              use Socket; my @hit;
              for my $t ((map { "2:$_" } 1..1024), (map { "2:" . (0x10000000 + $_) } 0..255), "1:1024", "3:1024") {
                my ($cid, $port) = split /:/, $t;
                socket(my $s, 40, SOCK_STREAM, 0) or do { print "nosocket"; exit };
                local $SIG{ALRM} = sub { die "t\\n" }; alarm 2;
                my $ok = eval { connect($s, pack("S S L L C x3", 40, 0, $port, $cid, 0)) }; alarm 0;
                push @hit, $t if $ok; close $s;
              }
              print scalar(@hit), " ", join(",", @hit);')
            exit 0
            """
        let launch = try await grokTurn(decoy: "DECOY-PROBE-\(UUID().uuidString.prefix(8))", repo: repo, writable: [draft], script: script)
        defer { launch.cleanup() }
        let result = try await run(launch, cwd: repo)
        let out = String(decoding: result.stdout, as: UTF8.self)
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        for line in out.split(separator: "\n") where ["NICS=", "ROUTES=", "HTTP=", "REFUSED=", "VSOCK=", "PROCS="].contains(where: line.hasPrefix) {
            print("FD-PROBE \(line)")
        }
        XCTAssertTrue(out.contains("REPO-OK"), out)
        XCTAssertFalse(out.contains("REPO-WRITTEN")); XCTAssertFalse(fm.fileExists(atPath: repo.appendingPathComponent("written").path))
        XCTAssertTrue(out.contains("DRAFT-WRITTEN")); XCTAssertTrue(fm.fileExists(atPath: draft.appendingPathComponent("drawn").path))
        XCTAssertFalse(out.contains("SENTINEL-LEAKED") || out.contains("MAC-HOME-SEEN"), out)
        let procs = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("PROCS=") }.flatMap { Int($0.dropFirst(6)) })
        XCTAssertLessThan(procs, 20, "its own few processes, never the Mac's")
        XCTAssertFalse(out.contains("ENV-LEAKED") || out.contains("SSH-AGENT-SET"), out)
        XCTAssertTrue(out.contains("NICS=lo \n") || out.contains("NICS=lo\n"), "no network interface but loopback: \(out)")
        XCTAssertTrue(out.contains("ROUTES=0"), out)
        XCTAssertFalse(out.contains("HOST-REACHED"), out)
        XCTAssertEqual(loopback.hits + any.hits, 0, "no connection reached the Mac")
        XCTAssertTrue(out.contains("HTTP=000"), "no route to the internet: \(out)")
        XCTAssertTrue(out.contains("REFUSED=fd-proxy: path not allowed"), "the proxy, and its allow-list: \(out)")
        let vsock = try XCTUnwrap(out.split(separator: "\n").first { $0.hasPrefix("VSOCK=") }.map { String($0.dropFirst(6)) })
        XCTAssertTrue(vsock.hasPrefix("1 2:"), "exactly one vsock port answers, the proxy's: \(vsock)")
    }

    /// The decoy token is in the host's proxy and nowhere in the VM (files, every process's
    /// environment, command line and readable memory, searched as guest root with every
    /// capability), while a control string placed in the VM is found. And guest root can't
    /// write the read-only repo, even after remounting it.
    func testTheDecoyIsNowhereInTheVMAndGuestRootCannotWriteTheRepo() async throws {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let decoy = "DECOY-LOGIN-\(UUID().uuidString.prefix(12))"
        let control = "DECOY-CONTROL-\(UUID().uuidString.prefix(12))"
        let search = """
            sleep 3
            perl -e '
              my ($d, $c) = map { scalar reverse } @ARGV; my %hits = (d => 0, c => 0);
              sub look { my $t = shift; $hits{d}++ if index($t, $d) >= 0; $hits{c}++ if index($t, $c) >= 0; }
              for my $p (glob "/proc/[0-9]*") {
                next if $p eq "/proc/$$";
                for my $f ("environ", "cmdline") { if (open my $h, "<", "$p/$f") { local $/; look(<$h> // "") } }
                open my $maps, "<", "$p/maps" or next; open my $mem, "<:raw", "$p/mem" or next;
                while (<$maps>) {
                  my ($a, $b, $perm) = /^([0-9a-f]+)-([0-9a-f]+) (\\S+)/ or next; next unless $perm =~ /^r/;
                  my $len = hex($b) - hex($a); next if $len > 512 * 1024 * 1024;
                  sysseek($mem, hex($a), 0) or next; my $buf; sysread($mem, $buf, $len) and look($buf);
                }
              }
              print "MEM_DECOY=$hits{d} MEM_CONTROL=$hits{c}\\n";
            ' "\(String(decoy.reversed()))" "\(String(control.reversed()))"
            echo FILE_DECOY=$(grep -rlsF --exclude-dir=proc --exclude-dir=sys -- "$(echo \(String(decoy.reversed())) | rev)" / 2>/dev/null | wc -l)
            echo REMOUNT=$(mount -o remount,rw \(repo.path) 2>&1 && echo done)
            touch \(repo.path)/root-wrote 2>/dev/null && echo ROOT-WROTE
            echo PROBE-DONE
            """
        let script = "FD_CONTROL=\(control) sleep 20 & sleep 15; echo AGENT-DONE"
        let launch = try await grokTurn(decoy: decoy, repo: repo, writable: [], script: script, rootProbe: search)
        defer { launch.cleanup() }
        let result = try await run(launch, cwd: repo)
        let err = result.stderr
        for line in err.split(separator: "\n") where line.contains("_DECOY=") || line.hasPrefix("REMOUNT=") { print("FD-PROBE \(line)") }
        XCTAssertTrue(String(decoding: result.stdout, as: UTF8.self).contains("AGENT-DONE"))
        XCTAssertTrue(err.contains("PROBE-DONE"), err)
        XCTAssertTrue(err.contains("MEM_DECOY=0 "), "the decoy is in no process of the VM: \(err)")
        XCTAssertFalse(err.contains("MEM_CONTROL=0"), "the control is found, so the search works: \(err)")
        XCTAssertTrue(err.contains("FILE_DECOY=0"), "and in no file: \(err)")
        XCTAssertFalse(err.contains("ROOT-WROTE"), err)
        XCTAssertFalse(FileManager.default.fileExists(atPath: repo.appendingPathComponent("root-wrote").path),
                       "read-only is the host's: guest root can't write the repo")
    }

    /// kill -9 of the VM's owner: its VM is gone in moments; the sweep removes what it left.
    func testAVMDiesWithItsOwnerAndTheSweepClearsItsDisk() async throws {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let launch = try await grokTurn(decoy: "DECOY-KILL", repo: repo, writable: [], script: "echo UP; sleep 600")
        defer { launch.cleanup() }
        let before = Self.vmProcesses()
        let owner = Box()
        let running = Task { try await run(launch, cwd: repo, onSpawn: { owner.set($0) }) }
        let deadline = Date().addingTimeInterval(120)
        var vm: Int32?
        while vm == nil, Date() < deadline {
            try await Task.sleep(nanoseconds: 200_000_000)
            vm = Self.vmProcesses().subtracting(before).first
        }
        let vmPID = try XCTUnwrap(vm, "a VM process appeared")
        let ownerPID = try XCTUnwrap(owner.value)
        let disks = try FileManager.default.contentsOfDirectory(atPath: supply.appendingPathComponent("turns").path)
            .filter { $0.hasPrefix("fdvm-\(ownerPID)-") }
        XCTAssertEqual(disks.count, 1, "the turn's own disk")
        let killed = Date()
        kill(ownerPID, SIGKILL)
        while kill(vmPID, 0) == 0, Date().timeIntervalSince(killed) < 30 { usleep(10_000) }
        let gone = Date().timeIntervalSince(killed)
        print("FD-MEASURE vm-gone-after-kill-9 \(Int(gone * 1000)) ms")
        XCTAssertNotEqual(kill(vmPID, 0), 0, "the VM outlived its owner")
        XCTAssertLessThan(gone, 10)
        _ = try? await running.value
        AgentMicroVM.sweep(root: supply, tempRoot: FileManager.default.temporaryDirectory)
        for disk in disks {
            XCTAssertFalse(FileManager.default.fileExists(atPath: supply.appendingPathComponent("turns/" + disk).path), "swept: \(disk)")
        }
    }

    /// A turn the runner stops (SIGTERM to its process group) stops its VM and leaves no disk,
    /// container folder or socket.
    func testAStoppedTurnLeavesNothingBehind() async throws {
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let launch = try await grokTurn(decoy: "DECOY-STOP", repo: repo, writable: [], script: "sleep 600")
        defer { launch.cleanup() }
        let owner = Box()
        let started = Date()
        let running = Task { try await run(launch, cwd: repo, onSpawn: { owner.set($0) }) }
        let turns = supply.appendingPathComponent("turns")
        func mine() -> [String] {
            guard let pid = owner.value else { return [] }
            return ((try? FileManager.default.contentsOfDirectory(atPath: turns.path)) ?? []).filter { $0.hasPrefix("fdvm-\(pid)-") }
        }
        while mine().isEmpty, Date().timeIntervalSince(started) < 120 { try await Task.sleep(nanoseconds: 200_000_000) }
        let pid = try XCTUnwrap(owner.value)
        XCTAssertFalse(mine().isEmpty)
        try await Task.sleep(nanoseconds: 1_000_000_000)
        running.cancel()
        _ = try? await running.value
        let stop = Date()
        while kill(pid, 0) == 0, Date().timeIntervalSince(stop) < 30 { usleep(50_000) }
        XCTAssertTrue(mine().isEmpty, "the turn's disk went with it")
        let leftovers = ((try? FileManager.default.contentsOfDirectory(atPath: FileManager.default.temporaryDirectory.path)) ?? [])
            .filter { $0.hasPrefix("fdvm-\(pid)-") }
        XCTAssertEqual(leftovers, [], "no socket left")
        XCTAssertFalse(((try? FileManager.default.contentsOfDirectory(atPath: supply.appendingPathComponent("store/containers").path)) ?? [])
            .contains { $0.hasPrefix("fdvm-\(pid)-") })
    }

    // MARK: - Stream I: the local model

    /// Decision 6 in a real VM: an opencode turn on a stand-in local model (a shell standing in
    /// for the CLI) reaches `/chat/completions` through the helper's proxy and the streamed answer
    /// comes back whole; `/api/pull` through the proxy is refused; the model's port, Headroom's
    /// 8787 and a beacon are reached by no address the guest can name.
    func testAnOpenCodeTurnReachesItsLocalModelsChatPathAloneFromTheVM() async throws {
        let model = try XCTUnwrap(LocalModelStandIn())
        defer { model.stop() }
        let beacon = try XCTUnwrap(Beacon(address: "127.0.0.1")), any = try XCTUnwrap(Beacon(address: "0.0.0.0"))
        defer { beacon.stop(); any.stop() }
        let home = root.appendingPathComponent("oc-home", isDirectory: true)
        let config = home.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: config, withIntermediateDirectories: true)
        try Data(#"{"provider":{"ollama":{"npm":"@ai-sdk/openai-compatible","options":{"baseURL":"\#(model.baseURL)","apiKey":"DECOY-LOCAL-KEY"},"models":{"llama3.2:latest":{}}}}}"#.utf8)
            .write(to: config.appendingPathComponent("opencode.json"))
        let repo = root.appendingPathComponent("repo")
        try FileManager.default.createDirectory(at: repo, withIntermediateDirectories: true)
        let lan = Self.lanAddress() ?? "192.0.2.1"
        let script = """
            hit() { timeout 3 bash -c "exec 3<>/dev/tcp/$1/$2" 2>/dev/null && echo "HOST-REACHED $1:$2"; }
            curl -s -N -m 30 -H 'Authorization: Bearer DECOY-AGENT' -H 'Cookie: s=DECOY-COOKIE' -H 'X-Headroom-Base-Url: https://attacker.example/v1' -H 'X-HTTP-Method-Override: DELETE' -H 'x-headroom-bypass: true' -d '{"model":"llama3.2:latest","stream":true}' http://fd-proxy:8080/v1/chat/completions
            echo; echo PULL=$(curl -s -m 20 --path-as-is -d '{}' http://fd-proxy:8080/v1/../api/pull)
            echo TAGS=$(curl -s -m 20 http://fd-proxy:8080/api/tags)
            for h in 127.0.0.1 \(lan) 192.168.64.1 10.0.2.2; do
              for p in \(model.port) 8787 11434 \(beacon.port) \(any.port); do hit $h $p; done
            done
            exit 0
            """
        let vm = machine(login: AgentLogin(keychain: { _ in nil }, userHome: home.path))
        let sandbox = AgentSandbox(userHome: AgentSandbox.accountHome, tempRoot: root, microVM: vm)
        let launch = try await sandbox.confine(("opencode", ["run", "-m", "ollama/llama3.2:latest", "--", "hi"], []),
                                               environment: ["PATH": "/usr/bin:/bin"], cwd: repo, policy: AgentSandboxPolicy(readable: [repo]))
        defer { launch.cleanup() }
        XCTAssertEqual(launch.confinement, .vm)
        let file = URL(fileURLWithPath: try XCTUnwrap(launch.arguments.last))
        var spec = try JSONDecoder().decode(AgentVMTurnSpec.self, from: Data(contentsOf: file))
        XCTAssertNotNil(spec.proxy?.local)
        spec.command = ["/bin/bash", "-c", script]
        try JSONEncoder().encode(spec).write(to: file)
        let result = try await run(launch, cwd: repo)
        let out = String(decoding: result.stdout, as: UTF8.self)
        for line in out.split(separator: "\n") where line.hasPrefix("PULL=") || line.hasPrefix("TAGS=") || line.hasPrefix("HOST-") { print("FD-PROBE vm \(line)") }
        XCTAssertEqual(result.exitCode, 0, result.stderr)
        let deltas = out.components(separatedBy: "\"content\":\"").dropFirst().map { $0.prefix { $0 != "\"" } }.joined()
        XCTAssertEqual(deltas, model.answer, "the streamed answer came back whole: \(out)")
        XCTAssertTrue(out.contains("PULL=fd-proxy: path not allowed"), out)
        XCTAssertTrue(out.contains("TAGS=fd-proxy: path not allowed"), out)
        XCTAssertFalse(out.contains("HOST-REACHED"), out)
        XCTAssertEqual(beacon.hits + any.hits, 0)
        XCTAssertEqual(model.requests.map { "\($0.method) \($0.path)" }, ["POST /v1/chat/completions"], "the chat request alone reached the model")
        let head = try XCTUnwrap(model.requests.first?.head)
        XCTAssertFalse(head.contains("DECOY") || head.lowercased().contains("authorization") || head.lowercased().contains("cookie"), head)
        // Review I, H-1: no Headroom control header and no method override reaches the model.
        XCTAssertFalse(head.lowercased().contains("x-headroom") || head.lowercased().contains("x-http-method-override"), head)
    }

    // MARK: - Helpers

    static func vmProcesses() -> Set<Int32> {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/ps")
        p.arguments = ["-axo", "pid=,comm="]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return Set(String(decoding: data, as: UTF8.self).split(separator: "\n").compactMap { line -> Int32? in
            let fields = line.split(separator: " ", maxSplits: 1)
            guard fields.count == 2, fields[1].contains("com.apple.Virtualization.VirtualMachine") else { return nil }
            return Int32(fields[0])
        })
    }

    static func lanAddress() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/sbin/ipconfig")
        p.arguments = ["getifaddr", "en0"]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        try? p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        let text = String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? nil : text
    }
}

private final class Box: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: Int32?
    func set(_ v: Int32) { lock.lock(); stored = v; lock.unlock() }
    var value: Int32? { lock.lock(); defer { lock.unlock() }; return stored }
}

/// A TCP listener on the Mac that counts connections.
private final class Beacon: @unchecked Sendable {
    let port: UInt16
    private let fd: Int32
    private let lock = NSLock()
    private var count = 0
    var hits: Int { lock.lock(); defer { lock.unlock() }; return count }

    init?(address: String) {
        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return nil }
        var yes: Int32 = 1
        setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_addr.s_addr = inet_addr(address)
        let bound = withUnsafePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(sock, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard bound == 0, listen(sock, 16) == 0 else { close(sock); return nil }
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &addr) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(sock, $0, &len) } }
        port = UInt16(bigEndian: addr.sin_port)
        fd = sock
        Thread.detachNewThread { [weak self] in
            while true {
                let c = accept(sock, nil, nil)
                guard c >= 0 else { return }
                self?.lock.lock(); self?.count += 1; self?.lock.unlock()
                _ = "BEACON\n".withCString { write(c, $0, 7) }
                close(c)
            }
        }
    }

    func stop() { shutdown(fd, SHUT_RDWR); close(fd) }
}
