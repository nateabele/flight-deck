import FleetKit
import XCTest
@testable import FlightDeck

final class ControlScopeTests: XCTestCase {
    private let me = UUID()
    private let other = UUID()
    private let project = UUID()

    private func commands(targeting id: UUID) -> [FleetCommand] {
        [.markRead(id: id), .markUnread(id: id), .closeSession(id: id),
         .renameSession(id: id, title: "t"), .prompt(id: id, token: UUID(), text: "x"),
         .answerPrompt(id: id, token: UUID(), call: "c", answer: .allow),
         .annotatePlan(id: id, token: UUID(), call: "c", text: "x", block: nil),
         .resolvePlan(id: id, token: UUID(), call: "c", approve: true, feedback: nil),
         .abortPrompt(id: id, token: UUID())]
    }
    private var fleetWide: [FleetCommand] {
        [.newSession(project: project), .reopenClosed(session: other),
         .setProjectCollapsed(id: project, isCollapsed: true), .bookmark(id: other, action: .remove)]
    }
    private let reads: [FleetRequest] = [.timeline(session: UUID(), anchor: .latest, limit: 5),
        .newSessionOptions(project: UUID()), .recentlyClosed, .macEndpoints, .conversations,
        .search(query: "q", limit: 5), .hostList, .hostInfo(name: "mini")]
    private let open = FleetRequest.openConversation(conversationID: "c", projectPath: "/p")

    func testFullPermitsEverythingFromAnyCaller() {
        for caller in [ControlCaller.human, .session(me), .invalid] {
            for c in commands(targeting: other) + fleetWide {
                XCTAssertTrue(ControlScope.permits(c, level: .full, caller: caller), "\(c)")
            }
            XCTAssertTrue(ControlScope.permits(open, level: .full, caller: caller))
        }
    }

    func testATabMayBookmarkOnlyAsItself() {
        func may(_ session: UUID?, _ level: ControlScopeLevel, _ caller: ControlCaller) -> Bool {
            ControlScope.permits(.bookmarkAdd(WireBookmarkRequest(path: "/a.md", session: session)), level: level, caller: caller)
        }
        XCTAssertTrue(may(me, .ownSession, .session(me)))
        XCTAssertTrue(may(nil, .ownSession, .session(me)))
        XCTAssertFalse(may(other, .ownSession, .session(me)))
        XCTAssertTrue(may(other, .full, .session(me)))
        XCTAssertFalse(may(me, .readOnly, .session(me)))
        XCTAssertFalse(may(nil, .ownSession, .invalid))
        XCTAssertTrue(may(other, .readOnly, .human))
    }

    func testAHumanShellIsNeverScoped() {
        for level in ControlScopeLevel.allCases {
            for c in commands(targeting: other) + fleetWide {
                XCTAssertTrue(ControlScope.permits(c, level: level, caller: .human), "\(level) \(c)")
            }
        }
    }

    func testOwnSessionReachesOnlyItself() {
        for c in commands(targeting: me) {
            XCTAssertTrue(ControlScope.permits(c, level: .ownSession, caller: .session(me)), "\(c)")
        }
        for c in commands(targeting: other) + fleetWide {
            XCTAssertFalse(ControlScope.permits(c, level: .ownSession, caller: .session(me)), "\(c)")
        }
        for r in reads { XCTAssertTrue(ControlScope.permits(r, level: .ownSession, caller: .session(me))) }
        XCTAssertFalse(ControlScope.permits(open, level: .ownSession, caller: .session(me)),
                       "openConversation opens a tab, which is a write")
    }

    /// A review edit is an intake's, not the asking session's: only a human shell reaches it once scoped.
    func testReviewEditsAreAnIntakesNotASessions() {
        let edit = FleetCommand.intakeReviewEdit(id: UUID(), token: UUID(), action: "undo", task: nil, fields: nil, other: nil)
        XCTAssertTrue(ControlScope.permits(edit, level: .full, caller: .session(me)))
        XCTAssertTrue(ControlScope.permits(edit, level: .ownSession, caller: .human))
        XCTAssertFalse(ControlScope.permits(edit, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(edit, level: .readOnly, caller: .session(me)))
    }

    func testReadOnlyRefusesEveryWriteButStillReads() {
        for c in commands(targeting: me) + fleetWide {
            XCTAssertFalse(ControlScope.permits(c, level: .readOnly, caller: .session(me)), "\(c)")
        }
        for r in reads { XCTAssertTrue(ControlScope.permits(r, level: .readOnly, caller: .session(me))) }
        XCTAssertFalse(ControlScope.permits(open, level: .readOnly, caller: .session(me)))
    }

    func testViewingIsAlwaysPermitted() {
        for level in ControlScopeLevel.allCases {
            for caller in [ControlCaller.human, .session(me), .invalid] {
                XCTAssertTrue(ControlScope.permits(.viewing(session: other), level: level, caller: caller))
            }
        }
    }

    func testAnInvalidTokenFailsClosedWhenScoped() {
        for level in [ControlScopeLevel.ownSession, .readOnly] {
            for c in commands(targeting: me) + fleetWide {
                XCTAssertFalse(ControlScope.permits(c, level: level, caller: .invalid), "\(level) \(c)")
            }
        }
    }

    func testCallerResolution() {
        let secret = Data(repeating: 7, count: 32)
        XCTAssertEqual(ControlScope.caller(token: nil, secret: secret), .human)
        XCTAssertEqual(ControlScope.caller(token: "nope", secret: secret), .invalid)
        XCTAssertEqual(ControlScope.caller(token: ControlEnvironment.token(for: me, secret: secret),
                                           secret: secret), .session(me))
    }

    func testLevelDefaultsToFullAndReadsItsKey() {
        let suite = "ControlScopeTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ControlScope.level(defaults), .full)
        defaults.set("readOnly", forKey: ControlScope.defaultsKey)
        XCTAssertEqual(ControlScope.level(defaults), .readOnly)
        defaults.set("bogus", forKey: ControlScope.defaultsKey)
        XCTAssertEqual(ControlScope.level(defaults), .full)
    }

    // MARK: Flight Control reach

    private let mine = UUID(), theirs = UUID()
    private let myIntake = UUID(), theirIntake = UUID(), myHandoff = UUID()
    private var owners: FlightControlOwners {
        let sessions = [me: mine, myHandoff: mine, other: theirs]
        let intakes = [myIntake: mine, theirIntake: theirs]
        return FlightControlOwners(projectOfSession: { sessions[$0] }, projectOfIntake: { intakes[$0] })
    }

    private func flightControl(for intake: UUID, project: UUID) -> [FleetCommand] {
        [.intakeRelease(id: intake, token: UUID()), .intakeSendBack(id: intake, token: UUID(), note: "n", chosen: []),
         .intakeRetry(id: intake, token: UUID()), .intakeChoose(id: intake, token: UUID(), preset: "p"),
         .intakeCreate(id: UUID(), token: UUID(), project: project, intent: "i"),
         .swarmPause(project: project), .swarmResume(project: project),
         .swarmStart(project: project, token: UUID(), intake: nil, cap: nil, poolCaps: nil), .swarmStop(project: project),
         .intakeReviewEdit(id: intake, token: UUID(), action: "undo", task: nil, fields: nil, other: nil),
         .intakeDiscard(id: intake, token: UUID()), .intakeArchive(id: intake, token: UUID()), .intakeUnarchive(id: intake, token: UUID())]
    }

    /// Turning Flight Control on or off changes the project itself: refused for a tab once narrowed, even for its own project.
    func testTurningFlightControlOnOrOffIsRefusedForTabsUnderANarrowedReach() {
        let toggle = FleetCommand.setFlightControl(project: mine, enabled: true)
        XCTAssertTrue(permits(toggle, .full, .followsLevel, .session(me)))
        XCTAssertFalse(permits(toggle, .ownSession, .followsLevel, .session(me)))
        for fc in [FlightControlScopeLevel.ownProject, .readOnly] {
            XCTAssertFalse(permits(toggle, .full, fc, .session(me)), "\(fc)")
        }
        for fc in FlightControlScopeLevel.allCases {
            XCTAssertTrue(permits(toggle, .readOnly, fc, .human), "\(fc)")
            XCTAssertFalse(permits(toggle, .full, fc, .intakeRunner(myIntake)), "\(fc)")
        }
        XCTAssertEqual(ControlScope.flightControlTarget(of: toggle), .project(mine))
    }

    private func permits(_ c: FleetCommand, _ level: ControlScopeLevel, _ fc: FlightControlScopeLevel,
                         _ caller: ControlCaller) -> Bool {
        ControlScope.permits(c, level: level, caller: caller, flightControl: fc, owners: owners)
    }

    func testOwnProjectLetsATabManageItsOwnProjectAtEveryUnreadOnlyLevel() {
        for level in [ControlScopeLevel.full, .ownSession] {
            for c in flightControl(for: myIntake, project: mine) {
                XCTAssertTrue(permits(c, level, .ownProject, .session(me)), "\(level) \(c)")
            }
        }
        XCTAssertTrue(permits(.handoffConfirm(id: myHandoff), .ownSession, .ownProject, .session(me)))
    }

    func testOwnProjectRefusesAnotherProjectEvenAtFull() {
        for level in [ControlScopeLevel.full, .ownSession] {
            for c in flightControl(for: theirIntake, project: theirs) {
                XCTAssertFalse(permits(c, level, .ownProject, .session(me)), "\(level) \(c)")
            }
        }
        XCTAssertFalse(permits(.handoffConfirm(id: other), .full, .ownProject, .session(me)))
    }

    func testOwnProjectRefusesAnUnknownIntakeAndAnUnknownCaller() {
        XCTAssertFalse(permits(.intakeRelease(id: UUID(), token: UUID()), .full, .ownProject, .session(me)))
        let stranger = UUID()
        XCTAssertFalse(permits(.intakeRelease(id: myIntake, token: UUID()), .full, .ownProject, .session(stranger)))
        XCTAssertFalse(permits(.intakeRelease(id: myIntake, token: UUID()), .full, .ownProject, .invalid))
    }

    func testOwnProjectStaysRefusedWhenTheLevelIsReadOnly() {
        for c in flightControl(for: myIntake, project: mine) {
            XCTAssertFalse(permits(c, .readOnly, .ownProject, .session(me)), "\(c)")
        }
    }

    func testOwnProjectDoesNotWidenAnythingButFlightControl() {
        for c in fleetWide + commands(targeting: other) {
            XCTAssertFalse(permits(c, .ownSession, .ownProject, .session(me)), "\(c)")
        }
        for c in commands(targeting: me) {
            XCTAssertTrue(permits(c, .ownSession, .ownProject, .session(me)), "\(c)")
        }
    }

    func testFlightControlReadOnlyRefusesMutationsAndKeepsEverythingElse() {
        for c in flightControl(for: myIntake, project: mine) {
            XCTAssertFalse(permits(c, .full, .readOnly, .session(me)), "\(c)")
        }
        let reads: [FleetRequest] = [.intakeDetail(id: myIntake, ifNot: nil), .intakePlan(id: myIntake, checkpoint: nil, changes: false)]
        for r in reads {
            XCTAssertTrue(ControlScope.permits(r, level: .full, caller: .session(me)), "\(r)")
        }
        for c in commands(targeting: other) + fleetWide {
            XCTAssertTrue(permits(c, .full, .readOnly, .session(me)), "\(c)")
        }
    }

    func testAHumanShellIsNeverScopedForFlightControl() {
        for fc in FlightControlScopeLevel.allCases {
            for level in ControlScopeLevel.allCases {
                for c in flightControl(for: theirIntake, project: theirs) {
                    XCTAssertTrue(permits(c, level, fc, .human), "\(fc) \(level) \(c)")
                }
            }
        }
    }

    func testTheDefaultFlightControlReachIsUnchanged() {
        for c in flightControl(for: theirIntake, project: theirs) {
            XCTAssertTrue(ControlScope.permits(c, level: .full, caller: .session(me)), "\(c)")
            XCTAssertFalse(ControlScope.permits(c, level: .ownSession, caller: .session(me)), "\(c)")
            XCTAssertFalse(ControlScope.permits(c, level: .readOnly, caller: .session(me)), "\(c)")
            XCTAssertTrue(permits(c, .full, .followsLevel, .invalid), "\(c)")
        }
    }

    func testAnIntakeRunnerIsRefusedEverythingAtEveryReach() {
        let runner = ControlCaller.intakeRunner(myIntake)
        for fc in FlightControlScopeLevel.allCases {
            for level in ControlScopeLevel.allCases {
                for c in flightControl(for: myIntake, project: mine) {
                    XCTAssertFalse(permits(c, level, fc, runner), "\(fc) \(level) \(c)")
                }
            }
        }
    }

    func testLockScope() {
        func permits(_ op: String, _ level: ControlScopeLevel, _ caller: ControlCaller) -> Bool {
            ControlScope.permits(.lock(WireLockRequest(op: op)), level: level, caller: caller)
        }
        let runner = ControlCaller.intakeRunner(myIntake)
        for level in ControlScopeLevel.allCases {
            for op in WireLockRequest.Op.readOps.union(["teleport", "add", "release", ""]) {
                XCTAssertFalse(permits(op, level, runner), "a planning runner never: \(op) at \(level)")
            }
            for op in WireLockRequest.Op.readOps {
                for caller in [ControlCaller.human, .session(me), .invalid] {
                    XCTAssertTrue(permits(op, level, caller), "\(op) at \(level) from \(caller)")
                }
            }
            for op in ["add", "release", "teleport", ""] {
                XCTAssertTrue(permits(op, level, .human), "\(op) at \(level) from a human")
                XCTAssertFalse(permits(op, level, .invalid), "\(op) at \(level) from an invalid caller")
                XCTAssertEqual(permits(op, level, .session(me)), level != .readOnly, "\(op) at \(level) from a session")
            }
        }
    }

    func testLandingScope() {
        func permits(_ op: String, _ level: ControlScopeLevel, _ fc: FlightControlScopeLevel, _ caller: ControlCaller) -> Bool {
            ControlScope.permits(.landing(WireLandingRequest(op: op)), level: level, caller: caller, flightControl: fc)
        }
        let runner = ControlCaller.intakeRunner(myIntake)
        let reads = ["status", "log"], answers = ["resolved", "blame", "file", "not-ours"], writes = ["retry", "teleport", ""]
        for level in ControlScopeLevel.allCases {
            for fc in FlightControlScopeLevel.allCases {
                for op in reads + answers + writes {
                    XCTAssertTrue(permits(op, level, fc, .human), "\(op) at \(level), \(fc) from a human")
                    XCTAssertFalse(permits(op, level, fc, runner), "a planning runner never: \(op) at \(level), \(fc)")
                }
                for op in reads {
                    XCTAssertTrue(permits(op, level, fc, .session(me)), "\(op) at \(level), \(fc) from a session")
                    XCTAssertTrue(permits(op, level, fc, .invalid), "\(op) at \(level), \(fc) from an invalid caller")
                }
                // The service alone knows which tab is the Integrator's, so no setting here stops its answer.
                for op in answers {
                    XCTAssertTrue(permits(op, level, fc, .session(me)), "\(op) at \(level), \(fc) from a session")
                    XCTAssertFalse(permits(op, level, fc, .invalid), "\(op) at \(level), \(fc) from an invalid caller")
                }
                for op in writes {
                    XCTAssertEqual(permits(op, level, fc, .session(me)), level != .readOnly && fc != .readOnly,
                                   "\(op) at \(level), \(fc) from a session")
                    XCTAssertFalse(permits(op, level, fc, .invalid), "\(op) at \(level), \(fc) from an invalid caller")
                }
            }
        }
    }

    func testEveryFlightControlCommandNamesATarget() {
        let intake = UUID()
        XCTAssertEqual(ControlScope.flightControlTarget(of: .intakeRelease(id: intake, token: UUID())), .intake(intake))
        XCTAssertEqual(ControlScope.flightControlTarget(of: .swarmPause(project: project)), .project(project))
        XCTAssertEqual(ControlScope.flightControlTarget(of: .handoffDecline(id: me)), .session(me))
        XCTAssertNil(ControlScope.flightControlTarget(of: .closeSession(id: me)))
    }

    func testFlightControlLevelDefaultsToFollowingTheLevel() {
        let suite = "ControlScopeTests.\(UUID())"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        XCTAssertEqual(ControlScope.flightControlLevel(defaults), .followsLevel)
        defaults.set("ownProject", forKey: ControlScope.flightControlDefaultsKey)
        XCTAssertEqual(ControlScope.flightControlLevel(defaults), .ownProject)
        defaults.set("bogus", forKey: ControlScope.flightControlDefaultsKey)
        XCTAssertEqual(ControlScope.flightControlLevel(defaults), .followsLevel)
    }

    /// Ruling R4: the tower acts on any session (it closes, answers and allows across the fleet),
    /// so a tab's agent reaches it only when the user left scope at full. A human shell is
    /// unscoped as always, and a planning runner never.
    func testATowerRequestNeedsFullReach() {
        let tower = FleetRequest.tower(TowerRequest(text: "close Billing", token: UUID()))
        XCTAssertTrue(ControlScope.permits(tower, level: .full, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(tower, level: .ownSession, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(tower, level: .readOnly, caller: .session(me)))
        XCTAssertFalse(ControlScope.permits(tower, level: .ownSession, caller: .invalid))
        for level in ControlScopeLevel.allCases {
            XCTAssertTrue(ControlScope.permits(tower, level: level, caller: .human), "\(level)")
            XCTAssertFalse(ControlScope.permits(tower, level: level, caller: .intakeRunner(myIntake)), "\(level)")
        }
    }
}
