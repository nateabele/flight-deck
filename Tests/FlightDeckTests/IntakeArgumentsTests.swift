import FleetKit
import XCTest

/// `flightdeck intake …` and `swarm pause|resume`: what the parser makes of each, how an intake
/// and the things inside one are named, the sentence each refusal becomes, and the help pages.
final class IntakeArgumentsTests: XCTestCase {
    private func parse(_ s: String...) throws -> CLIInvocation { try CLIArguments.parse(s) }

    private func verb(_ s: String...) throws -> IntakeCommand.Verb {
        guard case .intake(let command) = try CLIArguments.parse(s).command else {
            XCTFail("not an intake verb: \(s)")
            return .ls(project: nil)
        }
        return command.verb
    }

    // MARK: Parsing

    func testLsTakesAnOptionalProject() throws {
        XCTAssertEqual(try verb("intake", "ls"), .ls(project: nil))
        XCTAssertEqual(try verb("intake", "ls", "app"), .ls(project: "app"))
    }

    func testShowViews() throws {
        XCTAssertEqual(try verb("intake", "show", "I"), .show(intake: "I", view: .detail))
        XCTAssertEqual(try verb("intake", "show", "I", "--review"), .show(intake: "I", view: .review))
        XCTAssertEqual(try verb("intake", "show", "I", "--plan"), .show(intake: "I", view: .plan(checkpoint: nil, changes: false)))
        XCTAssertEqual(try verb("intake", "show", "I", "--plan", "--checkpoint", "3", "--changes"),
                       .show(intake: "I", view: .plan(checkpoint: 3, changes: true)))
        XCTAssertThrowsError(try parse("intake", "show", "I", "--plan", "--review"))
        XCTAssertThrowsError(try parse("intake", "show", "I", "--checkpoint", "3"), "--checkpoint needs --plan")
        XCTAssertThrowsError(try parse("intake", "show"))
    }

    func testCreateTakesTheWordsAfterTheDashesAsTheIntent() throws {
        XCTAssertEqual(try verb("intake", "create", "app", "--", "fix", "the", "login"), .create(project: "app", intent: "fix the login"))
        XCTAssertEqual(try verb("intake", "create", "app", "fix it"), .create(project: "app", intent: "fix it"))
        XCTAssertThrowsError(try parse("intake", "create", "app"), "no intent")
        XCTAssertThrowsError(try parse("intake", "create", "app", "--", "  "))
    }

    func testWaitStatesAttentionAndTimeout() throws {
        XCTAssertEqual(try verb("intake", "wait", "I", "--state", "review", "--timeout", "2m"),
                       .wait(intake: "I", states: ["review"], attention: false, timeout: 120))
        XCTAssertEqual(try verb("intake", "wait", "I", "--state", "needs-answers,released", "--state", "failed"),
                       .wait(intake: "I", states: ["needsAnswers", "released", "failed"], attention: false, timeout: nil))
        XCTAssertEqual(try verb("intake", "wait", "I", "--attention"), .wait(intake: "I", states: [], attention: true, timeout: nil))
        XCTAssertThrowsError(try parse("intake", "wait", "I"), "nothing to wait for")
        XCTAssertThrowsError(try parse("intake", "wait", "I", "--state", "reviewing"), "a state that can never hold")
    }

    func testReleaseAndSendBack() throws {
        XCTAssertEqual(try verb("intake", "release", "I"), .release(intake: "I"))
        XCTAssertEqual(try verb("intake", "send-back", "I", "--note", "split it", "--chosen", "T-1", "--chosen", "T-2"),
                       .sendBack(intake: "I", note: "split it", chosen: ["T-1", "T-2"]))
        XCTAssertEqual(try verb("intake", "send-back", "I"), .sendBack(intake: "I", note: nil, chosen: []))
    }

    func testReviewOps() throws {
        for action in ["drop", "restore", "confirm"] {
            XCTAssertEqual(try verb("intake", action, "I", "T-1"), .reviewOp(intake: "I", task: "T-1", action: action))
            XCTAssertThrowsError(try parse("intake", action, "I"), "\(action) without a task")
        }
    }

    func testAnswerNeedsAnswersOrRecommended() throws {
        XCTAssertEqual(try verb("intake", "answer", "I", "--answer", "q1=a", "--answer", "q2=b,c"),
                       .answer(intake: "I", answers: ["q1=a", "q2=b,c"], recommended: false))
        XCTAssertEqual(try verb("intake", "answer", "I", "--recommended"), .answer(intake: "I", answers: [], recommended: true))
        XCTAssertThrowsError(try parse("intake", "answer", "I"))
        XCTAssertThrowsError(try parse("intake", "answer", "I", "--answer", "no-equals"))
    }

    func testFidelityNamesMapToTheWire() throws {
        XCTAssertEqual(try verb("intake", "choose", "I", "single-task"), .choose(intake: "I", preset: IntakeArguments.singleTaskPreset))
        XCTAssertEqual(try verb("intake", "choose", "I", "task"), .choose(intake: "I", preset: IntakeArguments.singleTaskPreset))
        XCTAssertEqual(try verb("intake", "choose", "I", "feature-plan"), .choose(intake: "I", preset: "featurePlan"))
        XCTAssertEqual(try verb("intake", "choose", "I", "fullPlan"), .choose(intake: "I", preset: "fullPlan"))
        XCTAssertEqual(try verb("intake", "choose", "I", "sketch"), .choose(intake: "I", preset: "sketch"))
        XCTAssertThrowsError(try parse("intake", "choose", "I", "huge"))
        XCTAssertThrowsError(try parse("intake", "start", "I", "single-task", "--config", "f.json"), "a single task has no rounds")
        XCTAssertEqual(try verb("intake", "start", "I", "sketch", "--config", "f.json"),
                       .start(intake: "I", preset: "sketch", configFile: "f.json"))
    }

    func testNoteForms() throws {
        XCTAssertEqual(try verb("intake", "note", "I", "tighten this", "--kind", "must-change", "--checkpoint", "2", "--block", "5", "--quote", "this"),
                       .note(intake: "I", change: .add(text: "tighten this", kind: "mustChange", checkpoint: 2, block: 5, quote: "this")))
        XCTAssertEqual(try verb("intake", "note", "I", "hello"),
                       .note(intake: "I", change: .add(text: "hello", kind: "comment", checkpoint: nil, block: nil, quote: nil)))
        let id = UUID().uuidString
        XCTAssertEqual(try verb("intake", "note", "I", "--remove", id), .note(intake: "I", change: .remove(note: id)))
        XCTAssertEqual(try verb("intake", "note", "I", "--retype", id, "--kind", "question"),
                       .note(intake: "I", change: .retype(note: id, kind: "question")))
        XCTAssertThrowsError(try parse("intake", "note", "I"), "no text")
        XCTAssertThrowsError(try parse("intake", "note", "I", "x", "--block", "1"), "--block needs --checkpoint")
        XCTAssertThrowsError(try parse("intake", "note", "I", "--retype", id), "--retype needs --kind")
        XCTAssertThrowsError(try parse("intake", "note", "I", "x", "--kind", "shout"))
    }

    func testTapeDefaultPlayRetryRounds() throws {
        XCTAssertEqual(try verb("intake", "tape", "I", "next-major"), .tape(intake: "I", command: "nextMajor"))
        XCTAssertEqual(try verb("intake", "tape", "I", "extend"), .tape(intake: "I", command: "extend"))
        XCTAssertThrowsError(try parse("intake", "tape", "I", "rewind"))
        XCTAssertEqual(try verb("intake", "default-play", "I", "to-review"), .defaultPlay(intake: "I", mode: "toReview"))
        XCTAssertEqual(try verb("intake", "retry", "I"), .retry(intake: "I"))
        XCTAssertEqual(try verb("intake", "rounds", "I", "--refinement-cap", "3", "--fresh-eyes", "off"),
                       .rounds(intake: "I", edit: IntakeCommand.RoundsEdit(refinementCap: 3, freshEyes: false)))
        XCTAssertThrowsError(try parse("intake", "rounds", "I"), "nothing to change")
        XCTAssertThrowsError(try parse("intake", "rounds", "I", "--config", "f.json", "--polish-cap", "2"), "--config is the whole config")
    }

    func testThreadsDiffsAndReply() throws {
        XCTAssertEqual(try verb("intake", "thread", "ls", "I"), .threadList(intake: "I"))
        XCTAssertEqual(try verb("intake", "thread", "show", "I", "T"), .threadShow(intake: "I", thread: "T"))
        XCTAssertEqual(try verb("intake", "thread", "resolve", "I", "T"), .threadResolve(intake: "I", thread: "T"))
        XCTAssertEqual(try verb("intake", "thread", "stop", "I", "T"), .threadStop(intake: "I", thread: "T"))
        XCTAssertEqual(try verb("intake", "thread", "send", "I", "why?", "--thread", "T"),
                       .threadSend(intake: "I", thread: "T", text: "why?", anchor: nil))
        XCTAssertEqual(try verb("intake", "thread", "send", "I", "why?", "--checkpoint", "2", "--block", "4", "--quote", "x"),
                       .threadSend(intake: "I", thread: nil, text: "why?", anchor: WireThreadAnchor(checkpoint: 2, block: 4, quote: "x")))
        XCTAssertThrowsError(try parse("intake", "thread", "send", "I", "why?", "--thread", "T", "--block", "4"))
        XCTAssertEqual(try verb("intake", "thread", "answer", "I", "T", "--recommended"),
                       .threadAnswer(intake: "I", thread: "T", answers: [], recommended: true))
        XCTAssertEqual(try verb("intake", "diff", "accept", "I", "T"), .diffDecide(intake: "I", thread: "T", diff: nil, accept: true))
        XCTAssertEqual(try verb("intake", "diff", "reject", "I", "T", "D"), .diffDecide(intake: "I", thread: "T", diff: "D", accept: false))
        XCTAssertThrowsError(try parse("intake", "diff", "maybe", "I", "T"))
        XCTAssertEqual(try verb("intake", "reply", "I", "T-1", "--field", "q=yes", "--note", "go"),
                       .reply(intake: "I", task: "T-1", fields: ["q=yes"], note: "go"))
        XCTAssertThrowsError(try parse("intake", "thread", "dance", "I"))
    }

    func testTokenIsMintedUnlessGiven() throws {
        guard case .intake(let plain) = try parse("intake", "release", "I").command else { return XCTFail() }
        XCTAssertNil(plain.token)
        let token = UUID()
        guard case .intake(let given) = try parse("intake", "release", "I", "--token", token.uuidString).command else { return XCTFail() }
        XCTAssertEqual(given.token, token)
        XCTAssertThrowsError(try parse("intake", "release", "I", "--token", "nope"))
    }

    func testSwarmPauseAndResume() throws {
        XCTAssertEqual(try parse("swarm", "pause", "app").command, .swarmControl(project: "app", intake: nil, pause: true))
        XCTAssertEqual(try parse("swarm", "resume", ".").command, .swarmControl(project: ".", intake: nil, pause: false))
        XCTAssertThrowsError(try parse("swarm", "pause"))
        XCTAssertThrowsError(try parse("swarm", "launch", "app"))
    }

    func testTheDetachedRunnersAreUntouched() throws {
        let id = UUID()
        XCTAssertEqual(try parse("intake", "run", id.uuidString, "--root", "/x").command, .intakeRun(id: id, root: "/x"))
        XCTAssertThrowsError(try parse("intake", "bogus", "I"))
        XCTAssertThrowsError(try parse("intake", "release", "I", "--bogus"))
    }

    func testOnlyFlightControlVerbsClaimTheCapabilities() throws {
        XCTAssertEqual(try parse("intake", "ls").command.advertisedCaps, [FleetCapability.flightControl, FleetCapability.swarm, FleetCapability.namedPaths, FleetCapability.executionStates, FleetCapability.landingState], "intake create is one of them")
        XCTAssertEqual(try parse("swarm", "pause", "p").command.advertisedCaps,
                       [FleetCapability.flightControl, FleetCapability.swarm, FleetCapability.executionStates, FleetCapability.landingState])
        XCTAssertEqual(try parse("tail").command.advertisedCaps, [])
        XCTAssertEqual(try parse("wait", "S", "--for", "idle").command.advertisedCaps, [])
    }

    // MARK: Naming

    private let project = UUID()
    private func summary(_ id: UUID = UUID(), _ title: String) -> WireIntakeSummary {
        WireIntakeSummary(id: id, title: title, state: "review", needsAttention: true, createdAt: Date())
    }
    private func fleet(_ intakes: [WireIntakeSummary]?) -> FleetSnapshot {
        FleetSnapshot(projects: [WireProject(id: project, name: "app", path: "/w/app", intakes: intakes)])
    }

    func testIntakeByFullIDPrefixAndTitle() {
        let a = summary(UUID(uuidString: "AAAA1111-0000-0000-0000-000000000000")!, "Fix login")
        let b = summary(UUID(uuidString: "AAAA2222-0000-0000-0000-000000000000")!, "Add dark mode")
        let f = fleet([a, b])
        XCTAssertEqual(CLIIntakeResolver.intake(a.id.uuidString, in: f), .success(a.id))
        XCTAssertEqual(CLIIntakeResolver.intake("aaaa2", in: f), .success(b.id), "a prefix, any case")
        XCTAssertEqual(CLIIntakeResolver.intake("Add dark mode", in: f), .success(b.id))
        XCTAssertEqual(CLIIntakeResolver.intake("aaaa", in: f), .failure(.ambiguous("aaaa", [a.id, b.id])))
        XCTAssertEqual(CLIIntakeResolver.intake("aaa", in: f), .failure(.notFound("aaa")), "below the 4-character floor")
        XCTAssertEqual(CLIIntakeResolver.intake("add dark", in: f), .failure(.notFound("add dark")), "a title is matched whole")
        let unknown = UUID().uuidString
        XCTAssertEqual(CLIIntakeResolver.intake(unknown, in: f), .failure(.notFound(unknown)))
    }

    func testATitleBeatsAPrefixAndTwinTitlesAreAmbiguous() {
        let cafe = summary(UUID(uuidString: "CAFE0000-0000-0000-0000-000000000000")!, "other")
        let titled = summary(UUID(), "cafe")
        XCTAssertEqual(CLIIntakeResolver.intake("cafe", in: fleet([cafe, titled])), .success(titled.id))
        let twin = summary(UUID(), "cafe")
        XCTAssertEqual(CLIIntakeResolver.intake("cafe", in: fleet([titled, twin])), .failure(.ambiguous("cafe", [titled.id, twin.id])))
    }

    func testIntakeNamingCanBeScopedToAProjectAndFindsItsProject() {
        let a = summary(UUID(), "one")
        let other = UUID()
        let f = FleetSnapshot(projects: [
            WireProject(id: project, name: "app", path: "/w/app", intakes: [a]),
            WireProject(id: other, name: "off", path: "/w/off"),
        ])
        XCTAssertEqual(CLIIntakeResolver.intake("one", in: f, project: project), .success(a.id))
        XCTAssertEqual(CLIIntakeResolver.intake("one", in: f, project: other), .failure(.notFound("one")))
        XCTAssertEqual(CLIIntakeResolver.project(of: a.id, in: f)?.id, project)
        XCTAssertEqual(CLIIntakeResolver.intake("one", in: fleet(nil)), .failure(.notFound("one")), "Flight Control off: no intakes")
    }

    func testPickByIdShownIdTitleAndPrefix() {
        let choices = [CLIChoice(key: "new:ab12cd", names: ["T-1"], title: "Add login"),
                       CLIChoice(key: "fd-77", names: ["fd-77"], title: "Fix logout"),
                       CLIChoice(key: "new:ab99ee", title: "Fix logout")]
        XCTAssertEqual(try CLIPick.one("t-1", among: choices).get().key, "new:ab12cd", "a shown id, any case")
        XCTAssertEqual(try CLIPick.one("new:ab12cd", among: choices).get().key, "new:ab12cd")
        XCTAssertEqual(try CLIPick.one("Add login", among: choices).get().key, "new:ab12cd")
        XCTAssertEqual(try CLIPick.one("new:ab9", among: choices).get().key, "new:ab99ee", "a prefix")
        XCTAssertThrowsError(try CLIPick.one("Fix logout", among: choices).get(), "two share a title")
        XCTAssertThrowsError(try CLIPick.one("new:", among: choices).get(), "both new: tasks match")
        XCTAssertThrowsError(try CLIPick.one("nope", among: choices).get())
        XCTAssertThrowsError(try CLIPick.one("T-", among: choices).get(), "below the floor")
    }

    // MARK: Answers

    private func question(_ id: String, _ kind: String, options: [String] = [], recommended: [String] = [], other: Bool = false) -> WireStructuredQuestion {
        WireStructuredQuestion(id: id, text: "Q \(id)", kind: kind,
                               options: options.map { WireOption(id: $0, label: $0.uppercased()) },
                               recommended: recommended, allowOther: other)
    }

    func testStructuredAnswersByKind() throws {
        let qs = [question("s", "single", options: ["a", "b"], other: true), question("m", "multi", options: ["x", "y", "z"]),
                  question("t", "toggle", options: ["on"]), question("w", "text")]
        let built = try StructuredAnswers.build(qs, given: ["s=B", "m=x, z", "t=yes", "w=hello there"], recommended: false).get()
        XCTAssertEqual(built, [WireStructuredAnswer(questionID: "s", selected: ["b"]),
                               WireStructuredAnswer(questionID: "m", selected: ["x", "z"]),
                               WireStructuredAnswer(questionID: "t", selected: ["on"]),
                               WireStructuredAnswer(questionID: "w", other: "hello there")])
        let other = try StructuredAnswers.build(qs, given: ["s=other:something", "m=none", "t=no", "w=x"], recommended: false).get()
        XCTAssertEqual(other[0], WireStructuredAnswer(questionID: "s", other: "something"))
        XCTAssertEqual(other[1].selected, [])
        XCTAssertEqual(other[2].selected, [])
    }

    func testStructuredAnswersRefuseWhatTheMacWould() {
        let qs = [question("s", "single", options: ["a", "b"]), question("w", "text")]
        XCTAssertNotNil(StructuredAnswers.build(qs, given: ["s=a"], recommended: false).failed, "w is unanswered")
        XCTAssertNotNil(StructuredAnswers.build(qs, given: ["s=c", "w=x"], recommended: false).failed, "no such option")
        XCTAssertNotNil(StructuredAnswers.build(qs, given: ["s=other:z", "w=x"], recommended: false).failed, "no other allowed")
        XCTAssertNotNil(StructuredAnswers.build(qs, given: ["q=a", "s=a", "w=x"], recommended: false).failed, "no such question")
        XCTAssertNotNil(StructuredAnswers.build(qs, given: ["s=a", "s=b", "w=x"], recommended: false).failed, "twice")
    }

    func testRecommendedFillsWhatIsNotGiven() throws {
        let qs = [question("s", "single", options: ["a", "b"], recommended: ["b"]), question("m", "multi", options: ["x"], recommended: ["x"])]
        let built = try StructuredAnswers.build(qs, given: ["s=a"], recommended: true).get()
        XCTAssertEqual(built, [WireStructuredAnswer(questionID: "s", selected: ["a"]), WireStructuredAnswer(questionID: "m", selected: ["x"])])
        XCTAssertNotNil(StructuredAnswers.build([question("w", "text")], given: [], recommended: true).failed,
                        "a text has nothing recommended to fall back on")
    }

    func testBlockerAnswersByFieldKind() throws {
        let blocker = WireTaskBlocker(key: "k", agentName: "agent", summary: "which?", fields: [
            WireBlockerField(id: "pick", label: "Pick", kind: "choice", options: ["red", "blue"]),
            WireBlockerField(id: "many", label: "Many", kind: "multi", options: ["a", "b", "c"]),
            WireBlockerField(id: "ok", label: "OK", kind: "check"),
            WireBlockerField(id: "why", label: "Why", kind: "text"),
        ])
        let answers = try BlockerAnswers.build(blocker, given: ["pick=BLUE", "many=a,c", "ok=yes", "Why=because"]).get()
        XCTAssertEqual(answers, ["pick": ["blue"], "many": ["a", "c"], "ok": ["true"], "why": ["because"]])
        XCTAssertEqual(try BlockerAnswers.build(blocker, given: ["ok=no"]).get(), [:], "an unticked check sends nothing")
        XCTAssertNotNil(BlockerAnswers.build(blocker, given: ["pick=green"]).failed)
        XCTAssertNotNil(BlockerAnswers.build(blocker, given: ["nope=1"]).failed)
        let wordsOnly = WireTaskBlocker(key: "k", agentName: "agent", summary: "hm")
        XCTAssertNotNil(BlockerAnswers.build(wordsOnly, given: ["a=b"]).failed)
        XCTAssertEqual(try BlockerAnswers.build(wordsOnly, given: []).get(), [:])
    }

    // MARK: Refusals

    /// Every code the Mac's intake and swarm handlers (`FleetService.apply`, `IntakeService`'s
    /// `phone*` ops and `ThreadRefusal`s) can answer, and the CLI's own: each has a sentence.
    func testEveryRefusalCodeHasASentence() {
        let codes = ["unknown_intake", "unknown_project", "no_flight_control", "intake_moved_on", "not_allowed", "unknown_command",
                     "unknown_mode", "unknown_preset", "no_agents", "rounds_changed", "invalid_config", "unknown_kind", "empty_note",
                     "unknown_checkpoint", "unknown_block", "note_consumed", "stale_questions", "not_awaiting_answers",
                     "unknown_question", "invalid_answer", "empty_message", "empty_intent", "unknown_thread", "thread_resolved",
                     "no_agent", "write_failed", "unknown_diff", "diff_stale", "diff_decided", "already_accepted", "unknown_op",
                     "unknown_action", "release_blocked", "review_unavailable", "not_blocked", "no_swarm", "out_of_scope", "unhandled",
                     "unsupported", "gone", "unexpected_reply",
                     "not_released", "bad_option", "already_running", "not_ready", "tasks_unreadable", "no_tasks", "launch_failed",
                     "not_in_review", "unknown_task", "unknown_field", "no_fields", "not_editable", "empty_title", "bad_estimate", "cycle",
                     "same_task", "duplicate_link", "no_such_link", "nothing_to_undo", "nothing_to_redo", "stale",
                     "release_in_progress", "intake_released", "round_running", "flight_control_setup_failed"]
        for code in codes {
            let sentence = IntakeRefusal.sentence(code: code, message: nil)
            XCTAssertFalse(code != "gone" && sentence.contains(code), "\(code) must be said in words, not echoed: \(sentence)")
            XCTAssertTrue(sentence.hasSuffix("."), "\(code): \(sentence)")
            XCTAssertTrue(IntakeRefusal.codes.contains(code), code)
        }
        XCTAssertEqual(Set(IntakeRefusal.codes), Set(codes), "a sentence for a code nothing sends, or a code with none")
    }

    func testTheMacsOwnSentenceIsSaidAsItCame() {
        XCTAssertEqual(IntakeRefusal.sentence(code: "refused: Write a note saying what to change.", message: nil),
                       "Write a note saying what to change.")
        XCTAssertEqual(IntakeRefusal.sentence(code: "brand_new_code", message: "Something specific."), "Something specific.")
        XCTAssertEqual(IntakeRefusal.sentence(code: "brand_new_code", message: nil), "Flight Deck refused (brand_new_code).")
        XCTAssertTrue(IntakeRefusal.sentence(code: "no_flight_control", message: nil, project: "app").contains("app"))
    }

    // MARK: Help

    func testEveryFlightControlVerbHasAPageWithinEightyColumns() {
        let verbs = ["intake ls", "intake show", "intake create", "intake wait", "intake release", "intake send-back",
                     "intake drop", "intake restore", "intake confirm", "intake reply", "intake answer", "intake choose",
                     "intake start", "intake rounds", "intake retry", "intake tape", "intake default-play", "intake note",
                     "intake thread", "intake diff", "swarm pause", "swarm resume", "intake", "swarm", "raw",
                     "landing status", "landing log", "landing retry", "landing integrator", "landing"]
        for verb in verbs {
            XCTAssertEqual(CLIHelp.topic(for: verb.components(separatedBy: " ")), verb)
            let text = CLIHelp.text(for: verb)
            XCTAssertTrue(text.hasPrefix("flightdeck \(verb) — "), verb)
            for line in text.components(separatedBy: "\n") where !line.hasPrefix("  flightdeck") {
                XCTAssertLessThanOrEqual(line.count, 80, "\(verb): \(line)")
            }
        }
        XCTAssertTrue(CLIHelp.overview.contains("Flight Control:"))
        for line in CLIHelp.overview.components(separatedBy: "\n") { XCTAssertLessThanOrEqual(line.count, 80, line) }
        XCTAssertEqual(try CLIArguments.parse(["intake", "wait", "--help"]).command, .help(topic: "intake wait"))
    }

    func testEveryVerbTheParserTakesIsOnAPage() {
        // Every subcommand `IntakeArguments` parses, so a verb added to the parser cannot ship with no page.
        let parsed = ["ls", "show", "create", "wait", "release", "send-back", "drop", "restore", "confirm", "reply", "answer", "choose",
                      "start", "rounds", "retry", "tape", "default-play", "note", "thread", "diff"]
        for sub in parsed { XCTAssertNotNil(CLIHelp.topic(for: ["intake", sub]), sub) }
    }

    func testRawHelpListsEveryOpTheWireCarries() {
        let wire = Set(FleetCommand.opNames + FleetRequest.opNames + InfraRequest.opNames + DelegateRequest.opNames)
        XCTAssertGreaterThan(wire.count, 60)
        XCTAssertEqual(RawHelp.documentedOps.subtracting(wire), [], "documented but not on the wire")
        XCTAssertEqual(wire.subtracting(RawHelp.documentedOps), [], "on the wire but missing from raw --help")
        let text = CLIHelp.text(for: "raw")
        for op in wire { XCTAssertTrue(text.contains(op), op) }
        XCTAssertTrue(text.contains("intake.blockerReply"))
        XCTAssertTrue(text.contains("task blockerKey answers text"))
        XCTAssertTrue(text.contains("→ flightdeck intake release"))
    }
}

private extension Result {
    var failed: Failure? { if case .failure(let error) = self { error } else { nil } }
}
