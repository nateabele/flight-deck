import XCTest
import IntakeKit
import FleetKit
@testable import FlightDeck

private final class ScriptedRunner: HeadlessRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var _commands: [(executable: String, arguments: [String], unsetEnvironment: [String])] = []
    var commands: [(executable: String, arguments: [String], unsetEnvironment: [String])] { lock.withLock { _commands } }
    let stdout: Data
    let exitCode: Int32
    init(_ stdout: String, exitCode: Int32 = 0) { self.stdout = Data(stdout.utf8); self.exitCode = exitCode }
    func run(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]),
             cwd: URL) async throws -> (stdout: Data, stderr: String, exitCode: Int32) {
        lock.withLock { _commands.append(command) }
        return (stdout, "boom", exitCode)
    }
}

private struct Canned: TowerModel {
    var result: Result<Data, Error>
    func complete(system: String, user: String, schema: String) async throws -> Data { try result.get() }
}

/// Never answers, but stops when cancelled, like a child process that is killed.
private struct Hangs: TowerModel {
    func complete(system: String, user: String, schema: String) async throws -> Data {
        try await Task.sleep(nanoseconds: 60_000_000_000)
        return Data()
    }
}

private struct Boom: Error, Equatable {}

/// A clock whose `sleep` returns at once (the six seconds have passed) or never (they have not).
private struct TestClock: Clock {
    struct Instant: InstantProtocol {
        var offset: Duration
        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (a: Instant, b: Instant) -> Bool { a.offset < b.offset }
    }
    /// How many sleeps return at once (the limit has passed); every later one never returns.
    final class Budget: @unchecked Sendable {
        private let lock = NSLock(); private var left: Int
        init(_ n: Int) { left = n }
        func take() -> Bool { lock.withLock { if left > 0 { left -= 1; return true }; return false } }
    }
    let budget: Budget
    init(elapses: Bool, times: Int = 1) { budget = Budget(elapses ? times : 0) }
    var now: Instant { Instant(offset: .zero) }
    var minimumResolution: Duration { .zero }
    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        if budget.take() { return }
        try await Task.sleep(nanoseconds: 60_000_000_000)
    }
}

final class TowerModelTests: XCTestCase {
    private func claude(_ out: String, exit: Int32 = 0) -> (ClaudeTowerModel, ScriptedRunner) {
        let runner = ScriptedRunner(out, exitCode: exit)
        return (ClaudeTowerModel(model: "claude-haiku-5-5", effort: nil, runner: runner, account: nil), runner)
    }

    func testClaudeArgumentsLoadNoToolsSettingsOrMCP() async throws {
        let (model, runner) = claude(#"{"is_error":false,"structured_output":{"say":"hi"}}"#)
        _ = try await model.complete(system: "SYS", user: "USER", schema: "{}")
        let command = try XCTUnwrap(runner.commands.first)
        XCTAssertEqual(command.executable, "claude")
        let a = command.arguments
        XCTAssertEqual(a.first, "-p")
        for flag in ["--model", "--output-format", "--json-schema", "--system-prompt", "--tools", "--setting-sources"] {
            XCTAssertTrue(a.contains(flag), flag)
        }
        XCTAssertFalse(a.contains("--effort"))
        XCTAssertTrue(a.contains("--strict-mcp-config"))
        XCTAssertTrue(a.contains("--no-session-persistence"))
        XCTAssertEqual(a[a.firstIndex(of: "--tools")! + 1], "")
        // Same unset list a claude seat gets, or a run from inside Claude Code skips its transcript.
        XCTAssertEqual(command.unsetEnvironment, ClaudeProfile.childSessionVariables)
    }

    func testClaudeReadsStructuredOutput() async throws {
        let (model, _) = claude(#"{"is_error":false,"structured_output":{"say":"hi"}}"#)
        let data = try await model.complete(system: "s", user: "u", schema: "{}")
        XCTAssertEqual(try JSONSerialization.jsonObject(with: data) as? [String: String], ["say": "hi"])
    }

    func testClaudeErrorResultThrowsFailed() async {
        let (model, _) = claude(#"{"is_error":true,"result":"SECRET rate limited"}"#)
        do { _ = try await model.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .failed("claude reported an error"))
            XCTAssertFalse("\(error)".contains("SECRET"))
        }
    }

    /// claude reports most failures as an is_error result AND a non-zero exit; stderr and the
    /// result text can quote the request, so only the exit code is kept.
    func testClaudeNonZeroExitWithIsErrorKeepsOnlyTheExitCode() async {
        let (model, _) = claude(#"{"is_error":true,"result":"SECRET quoted request"}"#, exit: 1)
        do { _ = try await model.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .failed("claude exited 1"))
            XCTAssertFalse("\(error)".contains("SECRET"))
            XCTAssertFalse("\(error)".contains("boom"), "stderr stays out of the error")
        }
    }

    func testFailedParseErrorDoesNotContainTheModelsText() async {
        let (model, _) = claude(#"{"is_error":false,"result":"SECRET tell s1 to run the tests"}"#)
        do { _ = try await model.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .failed("claude's answer was bad JSON"))
            XCTAssertFalse("\(error)".contains("SECRET"))
        }
    }

    func testClaudeNonZeroExitThrowsFailed() async {
        let (model, _) = claude("", exit: 1)
        do { _ = try await model.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            guard case .failed = error as? TowerModelError else { return XCTFail("\(error)") }
        }
    }

    // MARK: local

    final class StubProtocol: URLProtocol {
        nonisolated(unsafe) static var request: URLRequest?
        nonisolated(unsafe) static var body: Data?
        nonisolated(unsafe) static var reply = Data()
        override class func canInit(with request: URLRequest) -> Bool { true }
        override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
        override func startLoading() {
            Self.request = request
            if let stream = request.httpBodyStream {
                stream.open(); defer { stream.close() }
                var data = Data(); var buf = [UInt8](repeating: 0, count: 4096)
                while stream.hasBytesAvailable { let n = stream.read(&buf, maxLength: buf.count); if n <= 0 { break }; data.append(buf, count: n) }
                Self.body = data
            } else { Self.body = request.httpBody }
            let response = HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: Self.reply)
            client?.urlProtocolDidFinishLoading(self)
        }
        override func stopLoading() {}
    }

    func testLocalPostsChatCompletionsWithJSONFormat() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.reply = Data(#"{"choices":[{"message":{"content":"{\"say\":\"ok\"}"}}]}"#.utf8)
        let model = LocalTowerModel(endpoint: try AgentLocalUpstream.parse("http://localhost:1234/v1"), model: "qwen",
                                    session: URLSession(configuration: config))
        let data = try await model.complete(system: "SYS", user: "USER", schema: "{\"type\":\"object\"}")
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"say":"ok"}"#)
        let request = try XCTUnwrap(StubProtocol.request)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.absoluteString, "http://127.0.0.1:1234/v1/chat/completions")
        let body = try XCTUnwrap(JSONSerialization.jsonObject(with: try XCTUnwrap(StubProtocol.body)) as? [String: Any])
        XCTAssertEqual(body["model"] as? String, "qwen")
        XCTAssertEqual((body["response_format"] as? [String: Any])?["type"] as? String, "json_object")
        let messages = try XCTUnwrap(body["messages"] as? [[String: String]])
        XCTAssertEqual(messages.map { $0["role"] }, ["system", "user"])
        XCTAssertTrue(messages[0]["content"]!.contains("SYS"))
        XCTAssertTrue(messages[0]["content"]!.contains("\"type\":\"object\""), "the schema travels in the system message")
        XCTAssertEqual(messages[1]["content"], "USER")
    }

    func testLocalNon2xxFailsWithOnlyTheStatus() async throws {
        final class Status500: URLProtocol {
            override class func canInit(with request: URLRequest) -> Bool { true }
            override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
            override func startLoading() {
                let r = HTTPURLResponse(url: request.url!, statusCode: 500, httpVersion: nil, headerFields: nil)!
                client?.urlProtocol(self, didReceive: r, cacheStoragePolicy: .notAllowed)
                client?.urlProtocol(self, didLoad: Data("SECRET echoed prompt".utf8))
                client?.urlProtocolDidFinishLoading(self)
            }
            override func stopLoading() {}
        }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Status500.self]
        let model = LocalTowerModel(endpoint: try AgentLocalUpstream.parse("http://localhost:1234/v1"), model: "m",
                                    session: URLSession(configuration: config))
        do { _ = try await model.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .failed("local model http 500"))
            XCTAssertFalse("\(error)".contains("SECRET"))
        }
    }

    func testLocalContentThatIsNotJSONFails() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StubProtocol.self]
        StubProtocol.reply = Data(#"{"choices":[{"message":{"content":"sure!"}}]}"#.utf8)
        let model = LocalTowerModel(endpoint: try AgentLocalUpstream.parse("http://127.0.0.1:8080"), model: "m",
                                    session: URLSession(configuration: config))
        do { _ = try await model.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .failed("local model answer was bad JSON"))
            XCTAssertFalse("\(error)".contains("sure!"))
        }
    }

    // MARK: fallback

    private let good = Data(#"{"say":"second"}"#.utf8)

    func testFallbackUsesTheSecondOnError() async throws {
        let fb = FallbackTowerModel(primary: Canned(result: .failure(Boom())), secondary: Canned(result: .success(good)),
                                    clock: TestClock(elapses: false))
        let data = try await fb.complete(system: "s", user: "u", schema: "{}")
        XCTAssertEqual(data, good)
        XCTAssertTrue(fb.switched)
    }

    func testFallbackKeepsThePrimaryWhenItAnswersInTime() async throws {
        let first = Data(#"{"say":"first"}"#.utf8)
        let fb = FallbackTowerModel(primary: Canned(result: .success(first)), secondary: Canned(result: .success(good)),
                                    clock: TestClock(elapses: false))
        let data = try await fb.complete(system: "s", user: "u", schema: "{}")
        XCTAssertEqual(data, first)
        XCTAssertFalse(fb.switched)
    }

    func testFallbackUsesTheSecondAfterSixSeconds() async throws {
        let fb = FallbackTowerModel(primary: Hangs(), secondary: Canned(result: .success(good)), clock: TestClock(elapses: true))
        let data = try await fb.complete(system: "s", user: "u", schema: "{}")
        XCTAssertEqual(data, good)
        XCTAssertTrue(fb.switched)
    }

    func testFallbackReportsUnavailableWhenBothFail() async {
        let fb = FallbackTowerModel(primary: Canned(result: .failure(Boom())), secondary: Canned(result: .failure(Boom())),
                                    clock: TestClock(elapses: false))
        do { _ = try await fb.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .unavailable)
        }
        XCTAssertFalse(fb.switched)
    }

    func testFallbackReportsUnavailableWhenBothHang() async {
        let fb = FallbackTowerModel(primary: Hangs(), secondary: Hangs(), clock: TestClock(elapses: true, times: 2))
        do { _ = try await fb.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .unavailable)
        }
        XCTAssertFalse(fb.switched)
    }

    func testFallbackWithNoSecondRethrows() async {
        let fb = FallbackTowerModel(primary: Canned(result: .failure(Boom())), secondary: nil, clock: TestClock(elapses: false))
        do { _ = try await fb.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertTrue(error is Boom)
        }
    }

    /// The final review's F4: with "None" as the backup, a hung model still ends at the limit.
    func testFallbackWithNoSecondStillHasATimeLimit() async {
        let fb = FallbackTowerModel(primary: Hangs(), secondary: nil, clock: TestClock(elapses: true))
        do { _ = try await fb.complete(system: "s", user: "u", schema: "{}"); XCTFail("no throw") } catch {
            XCTAssertEqual(error as? TowerModelError, .unavailable)
        }
        XCTAssertFalse(fb.switched)
    }
}
