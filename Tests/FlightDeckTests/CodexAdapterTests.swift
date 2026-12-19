import XCTest
@testable import FlightDeck

@MainActor
final class CodexAdapterTests: XCTestCase {
    /// Records the call order and answers each method with a canned result.
    final class ScriptedTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var methods: [String] = []
        /// The params of the latest call to each method.
        private(set) var params: [String: [String: Any]] = [:]
        var threadID = "01a01269-baa6-7493-8d15-8fa21bcb602b"
        var failNameSet = false
        /// `thread/read`'s `thread` object; empty answers like an idle, unnamed thread.
        var readThread = "{}"

        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(
                with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String else { return }
            methods.append(method)
            params[method] = obj["params"] as? [String: Any]
            guard let id = obj["id"] as? Int else { return }
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"\#(threadID)","cwd":"/w/a","path":"/r/\#(threadID).jsonl"}}}"#)
            case "thread/name/set":
                onLine?(failNameSet
                    ? #"{"id":\#(id),"error":{"code":-32000,"message":"boom"}}"#
                    : #"{"id":\#(id),"result":{}}"#)
            case "thread/read":
                onLine?(#"{"id":\#(id),"result":{"thread":\#(readThread)}}"#)
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    /// Answers `thread/start` with a `thread` object that carries no `path` at all — the
    /// "unusable path" case, distinct from a path that is present but whose file
    /// `rolloutExists` reports missing. Kept separate from `ScriptedTransport` because that
    /// one always emits `path`.
    private final class PathlessTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var methods: [String] = []

        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            methods.append(method)
            switch method {
            case "thread/start":
                onLine?(#"{"id":\#(id),"result":{"thread":{"id":"01a01269-baa6-7493-8d15-8fa21bcb602b"}}}"#)
            default:
                onLine?(#"{"id":\#(id),"result":{}}"#)
            }
        }
    }

    /// Answers `thread/list` with a scripted `data` array (or a scripted error), and records
    /// the params it was sent so the request-shape test can assert on them directly. Kept
    /// separate from `ScriptedTransport`, which has no `thread/list` case of its own and
    /// whose existing scripts are about `thread/start`'s sequence, not this one's.
    private final class ThreadListTransport: CodexTransport {
        var onLine: ((String) -> Void)?
        private(set) var methods: [String] = []
        private(set) var lastParams: [String: Any]?
        /// Raw JSON for the `data` array codex would answer with — set per test.
        var data = "[]"
        /// When set, `thread/list` answers with this error instead of a result.
        var error: (code: Int, message: String)?

        func send(_ line: String) {
            guard let obj = try? JSONSerialization.jsonObject(with: Data(line.utf8)) as? [String: Any],
                  let method = obj["method"] as? String, let id = obj["id"] as? Int else { return }
            methods.append(method)
            lastParams = obj["params"] as? [String: Any]
            if let error {
                onLine?(#"{"id":\#(id),"error":{"code":\#(error.code),"message":"\#(error.message)"}}"#)
            } else {
                onLine?(#"{"id":\#(id),"result":{"data":\#(data),"nextCursor":null,"backwardsCursor":null}}"#)
            }
        }
    }

    private func makeAdapter() -> (CodexAdapter, ScriptedTransport) {
        let t = ScriptedTransport()
        // Every fixture's `thread["path"]` is a fake, non-existent path (`/r/<id>.jsonl`), so
        // the production `rolloutExists` default would fail every one of these tests the
        // moment `prepare`'s history-contract check exists. Stubbed true here rather than
        // weakening the four-call-sequence assertions the tests below depend on.
        return (CodexAdapter(rpc: CodexRPC(transport: t), rolloutExists: { _ in true }), t)
    }

    func testPrepareStartsThenNamesTheThread() async throws {
        let (adapter, t) = makeAdapter()
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        // Order is load-bearing: thread/start alone does NOT persist the thread, so naming
        // it is what commits it — under the `legacy` history contract `CodexAdapter`
        // pins. Reversing these leaves a thread codex cannot resume.
        // The archive/unarchive pair that follows releases the writer lock `thread/start`
        // takes out — see the comment at that call site in `CodexAdapter.prepare` — and
        // must come after naming (archiving an unnamed thread has no rollout to archive)
        // and in that internal order (unarchiving before archiving is meaningless).
        XCTAssertEqual(t.methods, ["thread/start", "thread/name/set", "thread/archive", "thread/unarchive"])
        XCTAssertEqual(binding.conversationID.uuidString.lowercased(), t.threadID)
        XCTAssertEqual(binding.transcriptURL?.path, "/r/\(t.threadID).jsonl")
    }

    func testPrepareFailsWhenTheThreadCannotBeCommitted() async {
        let (adapter, t) = makeAdapter()
        t.failNameSet = true
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        do {
            _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
            XCTFail("an uncommitted thread must not be handed back — `codex resume` would fail on it")
        } catch {}
    }

    /// The diagnostic added for the paginated-history breakage: a missing rollout must
    /// surface as `AgentLaunchError.prepareFailed`, naming the real cause, rather than as
    /// codex's own raw `-32600 no rollout found for thread id <id>` — which is exactly what
    /// `thread/archive` would answer with if this check did not exist.
    func testPrepareDiagnosesAMissingRolloutRatherThanLettingCodexsRawErrorSurface() async {
        let t = ScriptedTransport()
        var adapter = CodexAdapter(rpc: CodexRPC(transport: t))
        adapter.rolloutExists = { _ in false }
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        do {
            _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
            XCTFail("a thread whose rollout never appeared is not resumable")
        } catch AgentLaunchError.prepareFailed {
            // expected — codex's own error must not reach the caller here.
        } catch {
            XCTFail("expected AgentLaunchError.prepareFailed, not codex's raw \(error)")
        }
        // The check sits between naming and archiving, so a missing rollout must be caught
        // before `thread/archive` runs — never surfaced as that call's own failure, and
        // never fired before `thread/name/set` either (that would trip on every healthy
        // thread, per the comment at the check's call site).
        XCTAssertEqual(t.methods, ["thread/start", "thread/name/set"],
                       "the missing-rollout check must fire before thread/archive, not after")
    }

    /// `historyMode == nil` means this codex predates the pin and was sent nothing — a
    /// materially different situation from the case below, so the message must say so.
    func testPrepareMissingRolloutMessageNamesTheUnpinnedCodexWhenHistoryModeIsNil() async {
        let t = ScriptedTransport()
        var adapter = CodexAdapter(rpc: CodexRPC(transport: t))
        adapter.rolloutExists = { _ in false }
        adapter.historyMode = nil
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        do {
            _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
            XCTFail("expected prepareFailed")
        } catch AgentLaunchError.prepareFailed(let why) {
            XCTAssertTrue(why.contains("no history-mode pin"),
                          "the nil-historyMode branch must say Flight Deck sent nothing: \(why)")
        } catch {
            XCTFail("expected AgentLaunchError.prepareFailed, got \(error)")
        }
    }

    /// `historyMode == "legacy"` means Flight Deck asked for the legacy contract and codex
    /// still did not honor it — more alarming than the nil case, and the message must differ.
    func testPrepareMissingRolloutMessageNamesTheBrokenPinWhenHistoryModeIsLegacy() async {
        let t = ScriptedTransport()
        var adapter = CodexAdapter(rpc: CodexRPC(transport: t))
        adapter.rolloutExists = { _ in false }
        adapter.historyMode = "legacy"
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        do {
            _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
            XCTFail("expected prepareFailed")
        } catch AgentLaunchError.prepareFailed(let why) {
            XCTAssertTrue(why.contains("legacy history contract"),
                          "the legacy-historyMode branch must say Flight Deck asked and was "
                          + "refused, not that nothing was sent: \(why)")
        } catch {
            XCTFail("expected AgentLaunchError.prepareFailed, got \(error)")
        }
    }

    /// The seam's own default path: when the rollout genuinely exists, the check must be
    /// invisible — the full four-call sequence still runs and `prepare` still succeeds.
    func testPrepareSucceedsWithTheFullSequenceWhenTheRolloutExists() async throws {
        let t = ScriptedTransport()
        var adapter = CodexAdapter(rpc: CodexRPC(transport: t))
        adapter.rolloutExists = { _ in true }
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        XCTAssertEqual(t.methods, ["thread/start", "thread/name/set", "thread/archive", "thread/unarchive"])
    }

    /// Pins the SEAM'S OWN default, not a stub of it — the only thing standing between
    /// `prepare`'s history-contract check and always-true. Every other test in this file
    /// (deliberately) overrides `rolloutExists`, and `CodexIntegrationTests`'s coverage of the
    /// real default needs a live codex and skips without one, so this is the only place in the
    /// hermetic suite that would catch the production closure being replaced with
    /// `{ _ in true }`. Exercised directly against `rolloutExists` rather than through
    /// `prepare`, because `prepare` has no other vantage point to observe it from.
    func testTheProductionRolloutExistsDefaultChecksTheRealFilesystem() throws {
        let adapter = CodexAdapter(rpc: CodexRPC(transport: ScriptedTransport()))
        let dir = URL(fileURLWithPath: NSTemporaryDirectory(), isDirectory: true)
        let real = dir.appendingPathComponent("codex-adapter-rollout-\(UUID().uuidString).jsonl")
        let missing = dir.appendingPathComponent("codex-adapter-rollout-\(UUID().uuidString).jsonl")
        try Data("{}".utf8).write(to: real)
        defer { try? FileManager.default.removeItem(at: real) }

        XCTAssertTrue(adapter.rolloutExists(real),
                      "a rollout actually written to disk must read as present")
        XCTAssertFalse(adapter.rolloutExists(missing),
                       "a sibling path nothing ever wrote must read as absent, not present")
    }

    /// The other half of "absent or unusable": a `thread/start` result
    /// whose `thread` object carries no `path` key at all, as opposed to a `path` that is
    /// present but whose rollout `rolloutExists` reports missing (the case above). Written so
    /// that rewriting the guard as `thread["path"] as? String ?? ""` would fail this test.
    func testPrepareDiagnosesAThreadStartResultWithNoRolloutPathAtAll() async {
        let t = PathlessTransport()
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))
        let session = Session(title: "my tab", workingDirectory: "/w/a")

        do {
            _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
            XCTFail("a thread whose rollout path codex never named is not resumable")
        } catch AgentLaunchError.prepareFailed {
            // expected — codex's own error must not reach the caller here.
        } catch {
            XCTFail("expected AgentLaunchError.prepareFailed, not codex's raw \(error)")
        }
        XCTAssertEqual(t.methods, ["thread/start", "thread/name/set"],
                       "an absent path must be caught before thread/archive runs, same as a "
                       + "path whose rollout does not exist")
    }

    func testLaunchCommandResumesTheBoundThread() async throws {
        let (adapter, t) = makeAdapter()
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        XCTAssertEqual(
            adapter.launchCommand(binding, session, .codex(CodexThreadOptions())),
            "codex resume \(t.threadID)\n"
        )
    }

    /// `resumeRestoredCodex`'s cold-create fallback (Task 2): a thread whose rollout never
    /// appeared — the trust prompt was never cleared — must not be handed `codex resume`, since
    /// codex answers that with "No saved session found" and exits to a bare shell.
    func testColdCreateCommandLaunchesFreshWhenTheRolloutIsMissing() async throws {
        let t = ScriptedTransport()
        var adapter = CodexAdapter(rpc: CodexRPC(transport: t))
        adapter.rolloutExists = { _ in true }
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))
        adapter.rolloutExists = { _ in false }

        XCTAssertEqual(
            adapter.coldCreateCommand(binding, session, .codex(CodexThreadOptions())),
            "codex\n",
            "a thread with no rollout on disk must fall back to a fresh session, not resume"
        )
    }

    /// The has-rollout branch must be unchanged: exactly the same string `resumeCommand`
    /// (and therefore the pre-fix call site) would have typed.
    func testColdCreateCommandResumesTheBoundThreadWhenTheRolloutExists() async throws {
        let (adapter, t) = makeAdapter()
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        XCTAssertEqual(
            adapter.coldCreateCommand(binding, session, .codex(CodexThreadOptions())),
            "codex resume \(t.threadID)\n"
        )
    }

    /// A restored tab whose binding carries no transcript path at all (never pinned) must
    /// count as "no rollout" — there is no path to check, so there is nothing to resume.
    func testColdCreateCommandLaunchesFreshWhenTheTranscriptURLIsNil() {
        let adapter = CodexAdapter(rpc: CodexRPC(transport: ScriptedTransport()), rolloutExists: { _ in true })
        let session = Session(
            id: UUID(), title: "t", workingDirectory: "/w/a",
            pinnedConversationID: UUID(), agent: .codex, transcriptPath: nil
        )
        let binding = adapter.binding(for: session)
        XCTAssertNil(binding.transcriptURL)

        XCTAssertEqual(
            adapter.coldCreateCommand(binding, session, .codex(CodexThreadOptions())),
            "codex\n",
            "a nil transcriptURL means no rollout to check — fall back to a fresh session"
        )
    }

    // MARK: - controlSocket appends the control-access flags to every launch line

    func testLaunchCommandAppendsTheControlAccessFlagsWhenASocketIsSet() async throws {
        let (baseAdapter, t) = makeAdapter()
        var adapter = baseAdapter
        adapter.controlSocket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        adapter.controlAccessSupported = true
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        let expectedFlags = CodexControlAccess.launchFlags(
            socket: adapter.controlSocket, options: CodexThreadOptions()
        ).joined(separator: " ")

        XCTAssertEqual(
            adapter.launchCommand(binding, session, .codex(CodexThreadOptions())),
            "codex resume \(t.threadID) \(expectedFlags)\n"
        )
    }

    /// `resumeCommand` delegates to `launchCommand` — this pins that the delegation itself,
    /// not just `launchCommand` in isolation, carries the flags through.
    func testResumeCommandAlsoAppendsTheControlAccessFlags() async throws {
        let (baseAdapter, t) = makeAdapter()
        var adapter = baseAdapter
        adapter.controlSocket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        adapter.controlAccessSupported = true
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        let expectedFlags = CodexControlAccess.launchFlags(
            socket: adapter.controlSocket, options: CodexThreadOptions()
        ).joined(separator: " ")

        XCTAssertEqual(
            adapter.resumeCommand(binding, session, .codex(CodexThreadOptions())),
            "codex resume \(t.threadID) \(expectedFlags)\n"
        )
    }

    func testColdCreateCommandsFreshLaunchBranchAlsoAppendsTheControlAccessFlags() throws {
        var adapter = CodexAdapter(rpc: CodexRPC(transport: ScriptedTransport()), rolloutExists: { _ in true })
        adapter.controlSocket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        adapter.controlAccessSupported = true
        let session = Session(
            id: UUID(), title: "t", workingDirectory: "/w/a",
            pinnedConversationID: UUID(), agent: .codex, transcriptPath: nil
        )
        let binding = adapter.binding(for: session)

        let expectedFlags = CodexControlAccess.launchFlags(
            socket: adapter.controlSocket, options: CodexThreadOptions()
        ).joined(separator: " ")

        XCTAssertEqual(
            adapter.coldCreateCommand(binding, session, .codex(CodexThreadOptions())),
            "codex \(expectedFlags)\n"
        )
    }

    /// The whole point of gating this behind a stored `nil` default: a tab launched before
    /// `FlightDeckApp` ever sets `controlSocket` (or under a UITest reset, which leaves it nil
    /// on purpose) must type EXACTLY what it typed before this feature existed.
    func testControlSocketNilLeavesEveryLaunchLineByteIdentical() async throws {
        let (adapter, t) = makeAdapter()
        XCTAssertNil(adapter.controlSocket, "nil is the required default — no opt-in, no flags")
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        XCTAssertEqual(adapter.launchCommand(binding, session, .codex(CodexThreadOptions())),
                       "codex resume \(t.threadID)\n")
        XCTAssertEqual(adapter.resumeCommand(binding, session, .codex(CodexThreadOptions())),
                       "codex resume \(t.threadID)\n")

        // The fresh-launch branch of `coldCreateCommand` (no rollout on disk) builds its own
        // line rather than delegating to `resumeCommand`, so it can drift on its own: pin it.
        let restored = Session(
            id: UUID(), title: "t", workingDirectory: "/w/a",
            pinnedConversationID: UUID(), agent: .codex, transcriptPath: nil
        )
        XCTAssertEqual(
            adapter.coldCreateCommand(adapter.binding(for: restored), restored, .codex(CodexThreadOptions())),
            "codex\n"
        )
    }

    // MARK: - controlAccessSupported gates the flags on the probed codex version

    /// The grant is verified only on codex-cli 0.155.1 and 0.157.1, and `network_proxy` is
    /// experimental: an older codex could reject the flags or honour them differently. So a
    /// socket alone must not add them — `SessionStore` sets `controlAccessSupported` from the
    /// version probe, and without it (below the floor, or never probed) the line is unchanged.
    func testASocketWithoutControlAccessSupportLeavesEveryLaunchLineUnchanged() async throws {
        let (baseAdapter, t) = makeAdapter()
        var adapter = baseAdapter
        XCTAssertFalse(adapter.controlAccessSupported,
                       "false is the required default — an unprobed codex gets no flags")
        adapter.controlSocket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        let session = Session(title: "my tab", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        XCTAssertEqual(adapter.launchCommand(binding, session, .codex(CodexThreadOptions())),
                       "codex resume \(t.threadID)\n")
        XCTAssertEqual(adapter.resumeCommand(binding, session, .codex(CodexThreadOptions())),
                       "codex resume \(t.threadID)\n")
        let restored = Session(
            id: UUID(), title: "t", workingDirectory: "/w/a",
            pinnedConversationID: UUID(), agent: .codex, transcriptPath: nil
        )
        XCTAssertEqual(
            adapter.coldCreateCommand(adapter.binding(for: restored), restored, .codex(CodexThreadOptions())),
            "codex\n"
        )
    }

    /// The socket arrives from `FlightDeckApp` via `SessionStore.controlSocket` and the
    /// support flag from the version probe in `startCodex` — two independent writers with no
    /// ordering between them. The flags must depend on both values, not on which came last.
    func testTheFlagsNeedBothTheSocketAndSupportInEitherOrder() async throws {
        let socket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        let expectedFlags = CodexControlAccess.launchFlags(socket: socket, options: CodexThreadOptions())
            .joined(separator: " ")

        for socketFirst in [true, false] {
            let (baseAdapter, t) = makeAdapter()
            var adapter = baseAdapter
            let session = Session(title: "my tab", workingDirectory: "/w/a")
            let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

            if socketFirst { adapter.controlSocket = socket } else { adapter.controlAccessSupported = true }
            XCTAssertEqual(adapter.launchCommand(binding, session, .codex(CodexThreadOptions())),
                           "codex resume \(t.threadID)\n",
                           "one of the two alone (socketFirst: \(socketFirst)) must add nothing")
            if socketFirst { adapter.controlAccessSupported = true } else { adapter.controlSocket = socket }
            XCTAssertEqual(adapter.launchCommand(binding, session, .codex(CodexThreadOptions())),
                           "codex resume \(t.threadID) \(expectedFlags)\n",
                           "both set (socketFirst: \(socketFirst)) must add the flags")
        }
    }

    // MARK: - shared daemon: permissions travel over the protocol, never the --remote line

    /// `codex --remote … resume` exits at once with "Permission overrides are not supported
    /// when resuming a remote task" for `--sandbox`, `approval_policy`, any
    /// `sandbox_workspace_write.*` key and the control-access profile (codex 0.164.0, probed
    /// live). `--model` and the other config keys are accepted.
    private let permissionOptions = CodexThreadOptions(
        model: "custom-model", sandbox: "workspace-write", approvalPolicy: "never",
        addDirs: ["/extra"], reasoningEffort: "high", networkAccess: true, approvalsReviewer: "user"
    )

    func testSharedDaemonLaunchLinesCarryNoPermissionOverrides() async throws {
        let (baseAdapter, t) = makeAdapter()
        var adapter = baseAdapter
        adapter.sharedSocketPath = "/tmp/codex.sock"
        adapter.controlSocket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        adapter.controlAccessSupported = true
        let session = Session(title: "t", workingDirectory: "/w/a")
        for options in [permissionOptions, CodexThreadOptions(model: "custom-model", reasoningEffort: "high")] {
            let binding = try await adapter.prepare(for: session, options: .codex(options))
            XCTAssertEqual(
                adapter.launchCommand(binding, session, .codex(options)),
                #"codex --remote 'unix:///tmp/codex.sock' resume \#(t.threadID) --model 'custom-model' --config 'model_reasoning_effort="high"'"# + "\n"
            )
            let fresh = Session(id: UUID(), title: "t", workingDirectory: "/w/a",
                                pinnedConversationID: UUID(), agent: .codex, transcriptPath: nil)
            XCTAssertEqual(
                adapter.coldCreateCommand(adapter.binding(for: fresh), fresh, .codex(options)),
                #"codex --remote 'unix:///tmp/codex.sock' --model 'custom-model' --config 'model_reasoning_effort="high"'"# + "\n"
            )
        }
    }

    func testSharedDaemonRebindAppliesPermissionsThroughThreadResume() async throws {
        let (baseAdapter, t) = makeAdapter()
        var adapter = baseAdapter
        adapter.sharedSocketPath = "/tmp/codex.sock"
        let session = Session(id: UUID(), title: "t", workingDirectory: "/w/a",
                              pinnedConversationID: UUID(uuidString: t.threadID)!, agent: .codex,
                              transcriptPath: "/r/\(t.threadID).jsonl")

        _ = try await adapter.rebind(for: session, options: .codex(permissionOptions))

        // Overrides only apply when the resume LOADS the thread, so an idle thread is
        // released by this connection first.
        XCTAssertEqual(t.methods, ["thread/read", "thread/unsubscribe", "thread/resume"])
        let params = try XCTUnwrap(t.params["thread/resume"])
        XCTAssertEqual(params["threadId"] as? String, t.threadID)
        XCTAssertEqual(params["sandbox"] as? String, "workspace-write")
        XCTAssertEqual(params["approvalPolicy"] as? String, "never")
        XCTAssertEqual(params["approvalsReviewer"] as? String, "user")
        XCTAssertEqual(params["model"] as? String, "custom-model")
        let config = try XCTUnwrap(params["config"] as? [String: Any])
        XCTAssertEqual(config["model_reasoning_effort"] as? String, "high")
        let workspace = try XCTUnwrap(config["sandbox_workspace_write"] as? [String: Any])
        XCTAssertEqual(workspace["writable_roots"] as? [String], ["/extra"])
        XCTAssertEqual(workspace["network_access"] as? Bool, true)
    }

    /// Unsubscribing could unload a thread mid-turn and lose the approval it is waiting on.
    func testSharedDaemonRebindNeverReleasesAThreadWithATurnInFlight() async throws {
        for flags in [#"[]"#, #"["waitingOnApproval"]"#] {
            let (baseAdapter, t) = makeAdapter()
            var adapter = baseAdapter
            adapter.sharedSocketPath = "/tmp/codex.sock"
            t.readThread = #"{"status":{"type":"active","activeFlags":\#(flags)}}"#
            let session = Session(id: UUID(), title: "t", workingDirectory: "/w/a",
                                  pinnedConversationID: UUID(uuidString: t.threadID)!, agent: .codex,
                                  transcriptPath: "/r/\(t.threadID).jsonl")
            _ = try await adapter.rebind(for: session, options: .codex(permissionOptions))
            XCTAssertEqual(t.methods, ["thread/read", "thread/resume"], "activeFlags \(flags)")
        }
    }

    func testRebindWithoutSharedDaemonOnlyReadsTheThread() async throws {
        let (adapter, t) = makeAdapter()
        let session = Session(id: UUID(), title: "t", workingDirectory: "/w/a",
                              pinnedConversationID: UUID(uuidString: t.threadID)!, agent: .codex,
                              transcriptPath: "/r/\(t.threadID).jsonl")
        _ = try await adapter.rebind(for: session, options: .codex(permissionOptions))
        XCTAssertEqual(t.methods, ["thread/read"])
    }

    /// The `--enable network_proxy -c permissions.flightdeck…` grant becomes thread config.
    func testSharedDaemonGrantsControlAccessThroughThreadConfig() async throws {
        let (baseAdapter, t) = makeAdapter()
        var adapter = baseAdapter
        adapter.sharedSocketPath = "/tmp/codex.sock"
        adapter.controlSocket = URL(fileURLWithPath: "/s/Flight Deck/control.sock")
        adapter.controlAccessSupported = true
        let session = Session(title: "t", workingDirectory: "/w/a")

        _ = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        let config = try XCTUnwrap(t.params["thread/start"]?["config"] as? [String: Any])
        XCTAssertEqual(config["default_permissions"] as? String, "flightdeck")
        XCTAssertEqual((config["features"] as? [String: Any])?["network_proxy"] as? Bool, true)
        let profile = try XCTUnwrap((config["permissions"] as? [String: Any])?["flightdeck"] as? [String: Any])
        XCTAssertEqual(profile["extends"] as? String, ":workspace")
        let network = try XCTUnwrap(profile["network"] as? [String: Any])
        XCTAssertEqual(network["enabled"] as? Bool, true)
        XCTAssertEqual(network["unix_sockets"] as? [String: String], ["/s/Flight Deck/control.sock": "allow"])
    }

    func testEveryLaunchPathCarriesConfiguredModelAndEffort() async throws {
        let (adapter, _) = makeAdapter()
        let session = Session(title: "t", workingDirectory: "/w/a")
        let options = AgentOptions.codex(CodexThreadOptions(model: "custom-model", reasoningEffort: "high"))
        let binding = try await adapter.prepare(for: session, options: options)
        for command in [adapter.launchCommand(binding, session, options),
                        adapter.resumeCommand(binding, session, options),
                        adapter.coldCreateCommand(adapter.binding(for: session), session, options)] {
            XCTAssertTrue(command.contains("--model 'custom-model'"))
            XCTAssertTrue(command.contains(#"--config 'model_reasoning_effort="high"'"#))
        }
    }

    func testRenameSendsThreadNameSet() async throws {
        let (adapter, t) = makeAdapter()
        let session = Session(title: "t", workingDirectory: "/w/a")
        let binding = try await adapter.prepare(for: session, options: .codex(CodexThreadOptions()))

        try await adapter.rename(binding, to: "renamed")

        XCTAssertEqual(t.methods.last, "thread/name/set",
                       "rename is a request, not text typed into a pty")
    }

    func testBindingForReadsTheAlreadySettledIdentity() {
        // `binding(for:)` is synchronous and codex cannot mint an id locally — the only
        // case it serves is a tab whose identity is already settled (restored from a
        // snapshot), so it must read straight off the session rather than call the RPC.
        let (adapter, t) = makeAdapter()
        let id = UUID()
        let session = Session(
            id: UUID(), title: "t", workingDirectory: "/w/a",
            pinnedConversationID: id, agent: .codex, transcriptPath: "/r/restored.jsonl"
        )

        let binding = adapter.binding(for: session)

        XCTAssertEqual(binding.conversationID, id)
        XCTAssertEqual(binding.transcriptURL?.path, "/r/restored.jsonl")
        XCTAssertTrue(t.methods.isEmpty, "binding(for:) must not talk to the app-server")
    }

    func testAsThreadStartParamsOmitsNilKeysRatherThanSendingNulls() {
        // An explicit null would pin the value in the JSON-RPC call and defeat the user's
        // own config.toml defaults, so unset fields must be absent, not null.
        let bare = CodexThreadOptions().asThreadStartParams(cwd: "/w/a", historyMode: nil)

        XCTAssertEqual(bare["cwd"] as? String, "/w/a")
        XCTAssertNil(bare["model"])
        XCTAssertNil(bare["sandbox"])
        XCTAssertNil(bare["approvalPolicy"])
        XCTAssertNil(bare["addDirs"])
        XCTAssertNil(bare["historyMode"])
        XCTAssertEqual(bare.count, 1)
    }

    func testAsThreadStartParamsIncludesEverySetField() {
        let full = CodexThreadOptions(
            model: "gpt-5-codex", sandbox: "workspace-write",
            approvalPolicy: "on-request", addDirs: ["/w/b", "/w/c"]
        ).asThreadStartParams(cwd: "/w/a", historyMode: nil)

        XCTAssertEqual(full["cwd"] as? String, "/w/a")
        XCTAssertEqual(full["model"] as? String, "gpt-5-codex")
        XCTAssertEqual(full["sandbox"] as? String, "workspace-write")
        XCTAssertEqual(full["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(full["addDirs"] as? [String], ["/w/b", "/w/c"])
    }

    func testAsThreadStartParamsIncludesHistoryModeWhenSetWithoutDisturbingOtherKeys() {
        // `historyMode` is the one deliberate exception to "omitted means codex's own
        // default" — see `CodexThreadOptions.asThreadStartParams`. `CodexAdapter` only ever
        // passes `"legacy"`, so that is what this pins.
        let params = CodexThreadOptions(
            model: "gpt-5-codex", sandbox: "workspace-write",
            approvalPolicy: "on-request", addDirs: ["/w/b", "/w/c"]
        ).asThreadStartParams(cwd: "/w/a", historyMode: "legacy")

        XCTAssertEqual(params["historyMode"] as? String, "legacy")
        XCTAssertEqual(params["cwd"] as? String, "/w/a")
        XCTAssertEqual(params["model"] as? String, "gpt-5-codex")
        XCTAssertEqual(params["sandbox"] as? String, "workspace-write")
        XCTAssertEqual(params["approvalPolicy"] as? String, "on-request")
        XCTAssertEqual(params["addDirs"] as? [String], ["/w/b", "/w/c"])
        XCTAssertNotNil(params["config"], "addDirs still routes through the config override")
        XCTAssertEqual(params.count, 7)
    }

    func testThreadsInDirectoryMapsEntriesInServerOrder() async throws {
        let t = ThreadListTransport()
        t.data = """
        [
          {"id":"01a0878d-3172-7c60-ac84-2a9805894a60","name":"Flesh out authoring UI plan",
           "path":"/Users/me/.codex/sessions/2026/09/09/a.jsonl","updatedAt":1788993339},
          {"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","name":"Fix the phone empty bug",
           "path":"/Users/me/.codex/sessions/2026/09/09/b.jsonl","updatedAt":1788980001}
        ]
        """
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))

        let threads = try await adapter.threads(inDirectory: "/w/a")

        XCTAssertEqual(threads.count, 2)
        XCTAssertEqual(threads[0].id, UUID(uuidString: "01a0878d-3172-7c60-ac84-2a9805894a60"))
        XCTAssertEqual(threads[0].name, "Flesh out authoring UI plan")
        XCTAssertEqual(threads[0].path, "/Users/me/.codex/sessions/2026/09/09/a.jsonl")
        XCTAssertEqual(threads[0].updatedAt, 1_788_993_339, "updatedAt is the seconds integer, verbatim")
        XCTAssertEqual(threads[1].id, UUID(uuidString: "01a01269-baa6-7493-8d15-8fa21bcb602b"))
        XCTAssertEqual(threads[1].name, "Fix the phone empty bug")
        XCTAssertEqual(threads[1].path, "/Users/me/.codex/sessions/2026/09/09/b.jsonl")
        XCTAssertEqual(threads[1].updatedAt, 1_788_980_001)
    }

    func testThreadsInDirectorySendsTheExactRequestShape() async throws {
        // This is the assertion that catches a silently-wrong query: `cwd` is matched as an
        // exact string, and a mismatch comes back `[]` with no error, forever.
        let t = ThreadListTransport()
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))

        _ = try await adapter.threads(inDirectory: "/w/some/dir")

        XCTAssertEqual(t.methods, ["thread/list"])
        let params = try XCTUnwrap(t.lastParams)
        XCTAssertEqual(params["cwd"] as? String, "/w/some/dir")
        XCTAssertEqual(params["sortKey"] as? String, "updated_at")
        XCTAssertEqual(params["sortDirection"] as? String, "desc")
        XCTAssertEqual(Set(params["sourceKinds"] as? [String] ?? []), ["cli", "vscode"])
        // The literal 10, not a reference to `codexThreadListLimit`, which is fileprivate to
        // `CodexAdapter.swift` — and a test that read the constant it is meant to pin would
        // agree with any value it was changed to. This one is load-bearing off-wire as well:
        // every thread the window drops falls to `reconcileCodexPins`' mtime fallback, so
        // shrinking it silently moves that decision off the timestamps codex reports.
        XCTAssertEqual(params["limit"] as? Int, 10)
    }

    func testThreadsInDirectoryReturnsEmptyArrayForEmptyData() async throws {
        let t = ThreadListTransport()
        t.data = "[]"
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))

        let threads = try await adapter.threads(inDirectory: "/w/a")

        XCTAssertTrue(threads.isEmpty, "empty data must map to [], not throw")
    }

    func testThreadsInDirectorySkipsAnEntryWithAnUnparseableID() async throws {
        let t = ThreadListTransport()
        t.data = """
        [
          {"id":"not-a-uuid","name":"broken","path":"/x.jsonl","updatedAt":1},
          {"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","name":"fine","path":"/y.jsonl","updatedAt":2}
        ]
        """
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))

        let threads = try await adapter.threads(inDirectory: "/w/a")

        XCTAssertEqual(threads.count, 1, "the one malformed entry must not lose the rest")
        XCTAssertEqual(threads[0].id, UUID(uuidString: "01a01269-baa6-7493-8d15-8fa21bcb602b"))
    }

    func testThreadsInDirectoryKeepsAnEntryWithNoPathAndNoName() async throws {
        let t = ThreadListTransport()
        t.data = """
        [{"id":"01a01269-baa6-7493-8d15-8fa21bcb602b","updatedAt":42}]
        """
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))

        let threads = try await adapter.threads(inDirectory: "/w/a")

        XCTAssertEqual(threads.count, 1, "a genuinely-nil path/name must not be dropped")
        XCTAssertNil(threads[0].path)
        XCTAssertNil(threads[0].name)
        XCTAssertEqual(threads[0].updatedAt, 42)
    }

    func testThreadsInDirectoryPropagatesARemoteErrorRatherThanReturningEmpty() async throws {
        // Task 4 must be able to tell "asked and there are none" apart from "could not ask" —
        // collapsing a broken app-server to [] would make the reconciler read it as "no
        // threads here" and silently do nothing.
        let t = ThreadListTransport()
        t.error = (code: -32000, message: "boom")
        let adapter = CodexAdapter(rpc: CodexRPC(transport: t))

        do {
            _ = try await adapter.threads(inDirectory: "/w/a")
            XCTFail("a remote error must propagate, not collapse to []")
        } catch CodexRPCError.remote(let code, let message) {
            XCTAssertEqual(code, -32000)
            XCTAssertEqual(message, "boom")
        } catch {
            XCTFail("expected CodexRPCError.remote, got \(error)")
        }
    }

    func testThreadsInDirectoryTimesOutRatherThanHangingOnASilentAppServer() async throws {
        // `readTimeout` is a `var` precisely so this can be driven low rather than waiting
        // out a real multi-second hang.
        var adapter = CodexAdapter(rpc: CodexRPC(transport: SilentTransport()))
        adapter.readTimeout = 0.05

        do {
            _ = try await adapter.threads(inDirectory: "/w/a")
            XCTFail("expected a timeout")
        } catch CodexRPCError.timeout {
            // expected
        } catch {
            XCTFail("expected CodexRPCError.timeout, got \(error)")
        }
    }
}

/// A transport that records nothing and answers nothing — every request it is sent hangs
/// forever, so the only way a caller unblocks is `readTimeout`'s own race. Used to prove
/// `threads(inDirectory:)` is genuinely bounded, the same way `read(_:)` already is.
private final class SilentTransport: CodexTransport {
    var onLine: ((String) -> Void)?
    func send(_ line: String) {}
}
