import XCTest
@testable import FlightDeck

/// The promise on the sheet, tested from the other side. `BugReportCollectorTests` plants private
/// things someone thought of. Here every string in every file the collector reads, every log line
/// and every file name holds a random word of its own, so a field nobody thought of fails too.
@MainActor
final class BugReportClosedWorldTests: XCTestCase {
    private var mac: MarkedMac!

    override func setUp() async throws { mac = try MarkedMac() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: mac.root) }

    func testWithTheConversationOffNothingAnyoneWroteIsInTheBundle() async throws {
        let files = try await mac.bundle(BugReportDraft(kind: .bug, area: .tabs, title: "Tabs stop", description: "They stay busy.", session: MarkedMac.tab))
        XCTAssertGreaterThan(files.count, 7, "\(files.keys.sorted())")
        XCTAssertEqual(files["app-log.jsonl"]?.split(separator: "\n").count, 60, "an empty report would pass too")
        XCTAssertGreaterThan(mac.markers.count, 300)
        for (name, text) in files { check(name, text) }
    }

    /// Only the plan and the notes of the one request the person chose stay as they were written.
    func testWithAPlanningRequestOnlyItsPlanAndItsNotesKeepTheirWords() async throws {
        var draft = BugReportDraft(kind: .bug, area: .planning, title: "Planning stops", description: "It failed.", session: MarkedMac.tab)
        draft.intake = MarkedMac.intake.uuidString
        var files = try await mac.bundle(draft)
        XCTAssertNotNil(files["intake.json"]); XCTAssertNotNil(files["intake-runs.json"]); XCTAssertNotNil(files["intake-estimates.jsonl"])
        XCTAssertTrue(try XCTUnwrap(files.removeValue(forKey: "intake-plan.md")).contains(mac.plan))

        var rounds = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(files.removeValue(forKey: "intake-rounds.json")).utf8)) as? [String: Any])
        var checkpoints = try XCTUnwrap(rounds["checkpoints"] as? [[String: Any]])
        for index in checkpoints.indices {
            var record = try XCTUnwrap(checkpoints[index]["record"] as? [String: Any])
            XCTAssertTrue((record.removeValue(forKey: "note") as? String)?.contains(mac.note) == true)
            checkpoints[index]["record"] = record
        }
        rounds["checkpoints"] = checkpoints
        files["intake-rounds.json without its notes"] = String(decoding: try JSONSerialization.data(withJSONObject: rounds), as: UTF8.self)
        for (name, text) in files { check(name, text) }
    }

    private func check(_ name: String, _ text: String) {
        let lower = text.lowercased()
        for word in MarkedMac.ordinary where lower.contains(word) { XCTFail("\(word) is in \(name): \(lower.range(of: word).map { lower[..<$0.lowerBound].suffix(80) } ?? "")") }
        for code in MarkedMac.codes where lower.contains(code) { XCTFail("\(code.debugDescription) is in \(name)") }
        for (marker, place) in mac.markers {
            // A piece of one counts: a cut in the middle of a name leaves most of it.
            for piece in [marker, String(marker.prefix(6)), String(marker.suffix(6))] where lower.contains(piece) || name.contains(piece) {
                let at = lower.range(of: piece).map { lower[..<$0.lowerBound].suffix(80) + " >>> " + lower[$0.lowerBound...].prefix(40) } ?? ""
                XCTFail("what \(place) holds is in \(name): \(at)")
                break
            }
        }
    }
}

/// A Mac whose every file is in the real shape (the fields were listed from a real one), with
/// nothing in it but markers, numbers, dates and the ids that tie the files together.
@MainActor
private final class MarkedMac {
    static let tab = UUID(), otherTab = UUID(), intake = UUID(), otherIntake = UUID(), swarm = UUID(), otherSwarm = UUID(), account = UUID()
    static let iso = "2026-12-15T15:00:00Z", now = Date(timeIntervalSince1970: 1_797_350_000)

    let root = FileManager.default.temporaryDirectory.appendingPathComponent("bug-report-marked-\(UUID().uuidString)").resolvingSymlinksInPath()
    private(set) var markers: [String: String] = [:]
    private(set) var plan = "", note = ""
    private var turn = 0
    private var place = ""
    private var state: URL { root.appendingPathComponent("state") }
    static let ordinary = ["dental", "clinic", "florist", "orchard", "bakery", "lawsuit", "invoice", "tenant"]
    /// What no file may hold, whoever's it is.
    static let codes = ["\u{1B}", "u001b", "x1b[", "\u{E000}", "\u{E001}", "\u{E004}"]
    private lazy var subject = "/Users/\(word("home"))/\(word("client"))/\(word("subject project"))"
    private lazy var other = "/Users/\(word("home"))/\(word("client")) \(word("client"))/\(word("other project"))"

    /// Lower case, so a check can ignore case, and with no vowel after the start, so none is a word.
    func word(_ what: String) -> String {
        let marker = "q" + String((0..<13).map { _ in "bcdfghjkmnpqrstvwxz23456789".randomElement()! })
        markers[marker] = place.isEmpty ? what : "\(place) \(what)"
        return marker
    }

    /// A value no one would expect, in a form that has hidden something from a redactor before.
    func any(_ what: String) -> String {
        turn += 1
        // With a client's sentence beside it, of ordinary words alone: a random word says nothing of those.
        let text = form(what) + (turn % 3 == 0 ? " " + MarkedMac.ordinary.joined(separator: " and the ") : "")
        // Every form in colour too, as a terminal, a log of one and JSON about one have it.
        switch turn / 18 % 5 {
        case 1: return "\u{1B}[1;32m\(text)\u{1B}[0m"
        case 2: return #"ok\u001b[31m\#(text)\u001b[0m"#
        case 3: return "done\u{1B}[2K" + text.replacingOccurrences(of: " ", with: "\u{1B}[0m \u{1B}[33m") + "\u{1B}]0;\(word(what))\u{07}"
        case 4: return #"\x1b[38;5;208m\#(text)\033[m"#
        default: return text
        }
    }

    private func form(_ what: String) -> String {
        let w = word(what)
        switch turn % 18 {
        case 14: return #"{"\#(w)":{"\#(word(what)) \#(word(what))":1},"status":"\#(word(what))","kind":"\#(word(what))","type":"\#(word(what))","model":"\#(word(what))","effort":"\#(word(what))"}"#
        case 15: return #"{\"\#(w)\":\"idle\",\"state\":\"\#(word(what))\"}"#
        case 16: return "API Error: 500 \(w)\nthen I changed \(word(what)) and \(word(what)).\nerror: could not open \(word(what))"
        case 17: return "could not save \(w).json: \(word(what)) (exit 1)"
        case 0: return #"it failed\n\#(w)\t\#(word(what))"#
        case 1: return "/Users/\(w)/\(word(what)) \(word(what))/\(word(what)).ts: not found"
        case 2: return "see https://\(w).\(word(what)).com/\(word(what))?token=\(word(what))"
        case 3: return #"{"error":{"message":"\#(w)","password":"\#(word(what)) \#(word(what))"}}"#
        case 4: return "\(w)@\(word(what)).org could not open \(w).\(word(what))"
        case 5: return "%2FUsers%2F\(w)%2F\(word(what))"
        case 6: return "/opt/\(w)/\(word(what)) exited with 1"
        case 7: return "\(w.uppercased())=\(word(what)) \(word(what))"
        case 8: return "git@github.com:\(w)/\(word(what)).git was refused"
        case 9: return "session \(w)-\(word(what))_\(word(what)) is gone"
        case 10: return #"{\"path\":\"\/Users\/\#(w)\/\#(word(what)).md\"}"#
        case 11: return "caf\u{65}\u{301}\(w) timed out"
        case 12: return "\(w)\u{200B}\(word(what))"
        default: return w
        }
    }

    /// `template` with a marker in place of every string, and in every key that is data. What ties
    /// one file to another (`Keep`) stays, or the collector would read none of them.
    struct Keep { var value: Any }
    private func marked(_ template: Any, _ path: String = "") -> Any {
        switch template {
        case let keep as Keep: return keep.value
        case is String: return any(path)
        case let list as [Any]: return list.map { marked($0, path) }
        case let object as [String: Any]:
            var out: [String: Any] = [:]
            for (key, value) in object { out[key == "*" ? word("\(path) key") : key] = marked(value, "\(path).\(key)") }
            out["later" + word("\(path) new key")] = any("\(path) new field")
            return out
        default: return template
        }
    }

    init() throws {
        let iso = Keep(value: Self.iso), agent = Keep(value: "claude")
        func id(_ id: UUID) -> Keep { Keep(value: id.uuidString) }
        let at = Keep(value: subject), elsewhere = Keep(value: other)

        func tab(_ tab: UUID, _ project: Keep, _ intake: UUID) -> [String: Any] {
            ["id": id(tab), "title": "", "agent": "", "activity": "", "intake": id(intake), "accountID": id(Self.account), "workingDirectory": project,
             "transcriptDirectory": Keep(value: "\(project.value)-worktrees/\(word("worktree"))"), "transcriptPath": "", "flywheelAgentName": "", "pinnedConversationID": id(UUID()),
             "cloudSessionID": "", "launchOverrides": ["model": "", "knobs": ["*": ""]], "apiError": ["kind": "", "status": 529]]
        }
        try json("sessions.json", [
            "sessionCounter": 4, "selectedSessionID": id(Self.tab), "owner": ["pid": 1, "procStart": 2], "projects": [["path": at, "isCollapsed": false], ["path": elsewhere]],
            "sessions": [tab(Self.tab, at, Self.intake), tab(Self.otherTab, elsewhere, Self.otherIntake)]])
        try json("known-projects.json", [["path": "", "lastUsed": 1]])

        func lease() -> [String: Any] { ["id": id(UUID()), "pool": "", "account": ["id": id(UUID()), "harness": agent, "label": ""]] }
        func swarm(_ swarm: UUID, _ project: Keep, _ intake: UUID, _ tab: UUID) -> [String: Any] {
            ["id": id(swarm), "project": project, "cap": 3, "state": "", "stopCause": "", "createdAt": iso, "lane": ["main": true], "poolCaps": ["*": 2], "spawnFailures": ["*": 1],
             "filter": ["intake": id(intake), "tasks": ["", ""]], "ranking": ["", ""], "waiting": [["task": "", "reason": ""]], "unroutable": [["task": "", "reason": ""]],
             "waitingOn": ["", ""], "banner": "", "claimFailures": ["*": ["reason": "", "wait": 60, "until": iso]], "returns": ["*": ["count": 1]],
             "launchRetry": ["config": "", "pauses": 1], "agents": [
                ["agentName": "", "session": id(tab), "task": "", "lastTask": "", "state": "", "stateSince": iso, "config": "", "marker": "", "block": "", "owedNotice": "",
                 "pendingClaim": "", "lease": lease()]]]
        }
        try json("swarms.json", ["v": 2, "swarms": [swarm(Self.swarm, at, Self.intake, Self.tab), swarm(Self.otherSwarm, elsewhere, Self.otherIntake, Self.otherTab)]])
        for swarm in [Self.swarm, Self.otherSwarm] {
            try lines("swarm-log/\(swarm.uuidString).jsonl", ["need", "error", ""].map { kind in
                ["at": iso, "kind": kind.isEmpty ? "" : Keep(value: kind) as Any, "detail": "", "task": "", "session": id(Self.tab), "fromAccount": "", "toAccount": "", "oldAgent": "", "outcome": ""]
            })
        }
        try json("leases.json", ["v": 1, "leases": [Self.tab.uuidString: ["alerted": false, "state": ["task": "", "failing": 23400], "stall": ["why": "", "alerts": 1]], "*": ["state": ["task": ""]]]])
        try json("reconciler.json", ["unstaffedSince": [Self.intake.uuidString: iso], "waitingSince": ["*": iso], "orphanSince": ["*": iso, "\(other)|\(word("orphan"))": iso]])
        try lines("lost-messages.jsonl", [["outcome": "", "receivedAt": iso, "project": "", "detail": "", "agentSession": "", "token": "", "report": [
            "stage": "", "session": "", "messageToken": "", "textLength": 9, "textPreview": "", "activity": "", "appBuild": "", "connection": "", "failureReason": ""]]])
        try json("hosts.json", ["hosts": [["slot": id(UUID()), "name": "", "serviceName": "", "endpoints": ["", ""], "platform": "", "pairedAt": iso]]])
        try json("infra.json", ["machines": [["name": "", "repoRoot": "", "cloud": "", "region": "", "instanceType": "", "state": "", "network": "", "failure": "", "address": "",
                                              "allowCIDR": "", "instanceID": "", "onOnlineCommand": "", "slot": id(UUID()), "hourlyUSD": 0.2]]])
        try json("infra-ledger.json", ["segments": [["name": "", "start": iso, "hourlyUSD": 1]]])
        try json("infra-provenance.json", ["resources": [["machine": "", "address": "", "id": "", "type": "", "cloud": ""]]])
        try json("delegation.json", ["runs": [["id": "", "host": "", "state": "", "status": 1, "kind": "", "applyMode": "", "command": "", "owner": id(Self.tab), "worktree": "",
                                               "request": ["cwd": "", "command": [""], "env": ["*": ""]], "snapshot": ["repoRoot": "", "worktreeName": "", "commit": ""]]]])

        func choice() -> [String: Any] { ["harness": "", "model": "", "effort": ""] }
        func seat() -> [String: Any] { ["persona": "", "choice": choice(), "fallback": choice()] }
        for intake in [Self.intake, Self.otherIntake] {
            let isSubject = intake == Self.intake, base = "intakes/\(intake.uuidString)"
            try json("\(base)/intake.json", [
                "id": id(intake), "projectPath": isSubject ? at : elsewhere, "createdAt": iso, "state": "", "title": "", "intent": "", "failure": "", "rawFailureOutput": "",
                "recommended": "", "chosenPreset": "", "recommendationReason": "", "estimateBasis": "", "triage": ["sessionID": "", "harness": "", "model": "", "effort": ""],
                "exchanges": [["questions": ["", ""], "answers": [""], "structured": [["id": "", "kind": "", "text": "", "options": [["id": "", "label": "", "detail": ""]]]],
                               "structuredAnswers": [["questionID": "", "selected": ["", ""], "other": ""]]]],
                "roundConfig": ["drafters": [seat()], "reviewers": [seat()], "synthesizer": seat(), "encoder": choice(), "defaultPlay": "", "crossCheck": "", "polishCap": 2],
                "changeSet": ["ops": [["op": "", "tempId": "", "kind": "", "taskKind": "", "type": "", "title": "", "description": "", "acceptance": "", "labels": ["", ""], "from": "", "to": "",
                                       "archRefs": [""], "kindProposal": ["name": "", "description": ""],
                                       "need": ["kind": "", "evidence": "", "source": "", "any_of": [["label": "", "probe": ["command": ""]]], "probe": ["command": "", "env": "", "timeout_s": 5]]]]],
                "reviewPatch": ["remove": [1], "replace": [["index": 1, "op": ["title": ""]]], "add": [["op": "", "tempId": ""]]],
                "release": ["releasedAt": iso, "appliedSteps": 1, "idMap": ["*": ""], "error": "", "warnings": [""], "untold": [""]],
                "swarmIDs": [id(isSubject ? Self.swarm : Self.otherSwarm)]])
            let noteText = word("note")
            if isSubject { note = noteText }
            let slot: [String: Any] = ["role": "", "persona": "", "status": "", "sessionID": "", "requested": choice(), "used": choice(), "diagnosis": ["category": "", "action": "", "detail": ""]]
            try json("\(base)/tape.json", ["status": "", "target": "", "pauseDiagnosis": ["category": "", "action": "", "detail": ""], "roundInProgress": ["stage": "", "round": 2], "checkpoints": [
                ["id": 1, "stage": "", "round": 0, "createdAt": iso, "record": ["note": Keep(value: "A note about \(noteText)."), "slots": [slot], "sectionsChanged": [""], "annotations": [["note": "", "anchor": ["quote": ""]]]]]]])
            let planText = word("plan")
            if isSubject { plan = planText }
            try raw("\(base)/checkpoints/1/plan.md", "# The plan\n\nBuild \(planText) first.\n")
            for name in ["draft-0-drafter-0", word("seat name")] {
                let seat = "\(base)/runs/\(name)"
                try json("\(seat)/run.json", ["pid": 12, "exitCode": 1, "started": iso, "finished": iso, "sessionID": "", "confinement": "", "confinementNote": ""])
                try json("\(seat)/activity.json", ["harness": "", "startedAt": iso, "error": "", "headline": "", "account": "", "conversation": "", "rateLimitStatus": "", "rateLimitWindows": [["name": "", "utilization": 0.5]],
                                                   "files": [["path": "", "kinds": [""]]], "footprint": ["*": 3], "recent": [["object": "", "verb": "", "kind": ""]], "action": ["object": "", "verb": ""]])
                try raw("\(seat)/stderr", (0..<14).map { any("stderr line \($0)") }.joined(separator: "\n"))
                // What the agent printed itself: no JSON, then JSON, and a half line.
                try raw("\(seat)/stdout", (0..<20).map { any("printed line \($0)") }.joined(separator: "\n") + "\n{\"type\":\"\(word("cut line"))\n")
                try lines("\(seat)/stdout", [["type": "", "subtype": "", "is_error": true, "stop_reason": "", "result": "", "error": ""], ["type": "", "message": "", "is_error": false, "result": ""]])
            }
            try json("\(base)/accounts.json", ["agents": ["claude": ["accountID": "", "label": "", "home": "", "lease": lease()], "*": ["accountID": "", "label": ""]]])
            try json("\(base)/calibration.json", ["ratio": 1.5, "medianByKind": ["*": 12]])
            try lines("\(base)/commands.jsonl", [["seq": 1, "command": ["kind": "", "markdown": "", "note": ["note": ""]]]])
            try lines("\(base)/threads/commands.jsonl", [["seq": 1, "command": ["kind": "", "text": ""]]])
            try lines("\(base)/estimate-history.jsonl", [["at": iso, "task": "", "from": 10, "to": 20, "basis": "", "source": "", "reason": ""]])
        }

        let crash: [String: Any] = [
            "procName": "", "procPath": "", "parentProc": "", "crashReporterKey": "", "modelCode": "", "cpuType": "", "version": "", "captureTime": "", "exception": ["type": "", "signal": "", "codes": "", "subtype": ""],
            "termination": ["namespace": "", "indicator": "", "reasons": [""], "details": [""]], "osVersion": ["train": "", "build": ""], "asi": ["*": [""], "libswiftCore.dylib": [""]],
            "bundleInfo": ["CFBundleVersion": ""], "threads": [["id": 1, "name": "", "queue": "", "frames": [["symbol": "", "imageIndex": 0, "imageOffset": 12, "sourceFile": ""]]]],
            "lastExceptionBacktrace": [["symbol": "", "imageIndex": 0]], "usedImages": [["name": "", "uuid": "", "path": "", "arch": ""]]]
        let header = marked(["app_version": "", "build_version": "", "timestamp": "", "bug_type": "", "os_version": "", "app_name": ""], "crash header")
        let dated = "2026-12-15-090000"
        try raw("../crashes/Flight Deck-\(dated)-\(word("crash file name")).ips", text(header) + "\n" + text(marked(crash, "crash")))
        try raw("../crashes/Flight Deck_\(dated)_\(word("hang file name")).diag", """
        Command:          \(any("hang command"))
        Event:            \(any("hang event"))
        Heaviest stack for the target process:
          106  \(word("hang symbol")) + 8 (\(word("hang image")) + 7184) [0x18367cc10]
        \(any("hang line"))
        """)
        for case let file as URL in FileManager.default.enumerator(at: root.appendingPathComponent("crashes"), includingPropertiesForKeys: nil)! {
            try FileManager.default.setAttributes([.modificationDate: Self.now.addingTimeInterval(-3600)], ofItemAtPath: file.path)
        }
        // One record as each agent writes it.
        try lines("../transcript.jsonl", [
            ["type": Keep(value: "assistant"), "timestamp": iso, "message": ["role": "", "stop_reason": "", "content": [["type": "", "text": ""]]]],
            ["type": Keep(value: "event_msg"), "timestamp": iso, "payload": ["type": "", "message": ""]],
            ["method": "", "timestamp": 1_797_350_000, "params": ["sessionId": "", "update": ["sessionUpdate": "", "content": ["text": ""], "status": ""]]],
            ["type": "", "created_at": "", "status": "", "content": "", "tool_calls": [["name": ""]]],
            ["type": Keep(value: "message"), "role": "", "time": 1_797_350_000_000, "error": ["name": ""], "parts": [["type": "", "text": ""]]]])
    }

    // MARK: Collecting

    private struct Log: BugReportLogReading {
        let lines: [Data]
        func read() async -> (lines: [Data], notes: [String]) { (lines, []) }
    }

    func bundle(_ draft: BugReportDraft) async throws -> [String: String] {
        let log = Log(lines: (0..<60).map { n in
            Data(text(marked(["timestamp": "", "category": n % 3 == 0 ? Keep(value: "locks") : "" as Any, "messageType": "", "processImagePath": "", "processID": 9, "formatString": "",
                              "eventMessage": ""], "log line \(n)")).utf8)
        })
        let live = marked([
            "takenAt": Keep(value: Self.iso), "settings": ["environmentNames": ["", ""], "customShell": true], "projects": [["project": Keep(value: other), "tabs": 1, "guided": true, "brief": ""], ["project": "", "guided": false, "brief": ""]],
            "accounts": [["id": Keep(value: Self.account.uuidString), "agent": "", "label": ""]],
            "tabs": [["id": Keep(value: Self.tab.uuidString), "project": Keep(value: other), "agent": "", "account": "", "conversation": "", "activity": "", "agentActivity": "", "waitingFor": "",
                      "apiError": ["kind": ""], "prompt": ["call": "", "unreadable": ""], "agentProcessStart": "", "composer": "", "moving": "", "queued": [["id": "", "characters": 3]]]],
            "statusFiles": [["pid": 1, "activity": "", "waitingFor": "", "conversation": "", "processStart": "", "account": ""]],
            "swarms": [["id": "", "project": Keep(value: other), "starting": [""], "unsettledClaims": [""], "agents": [["session": "", "health": ""]]]],
            "supervisor": ["passes": 1, "refusals": ["*": ""]],
            "intake": ["id": "", "state": "", "waitingToStart": "", "haltAsked": "", "runningSeats": [""], "blockedTasks": [""], "pause": "", "stalled": [""],
                       "tasks": [["id": "", "status": "", "assignee": "", "why": "", "waitsOn": [""], "updatedAt": "", "labels": [""]]]],
            "hosts": [["host": "", "platform": "", "state": "", "reason": ""]]] as [String: Any], "live state")
        let data = Data(text(live).utf8), subject = subject, other = other, transcript = root.appendingPathComponent("transcript.jsonl")
        let identity = BugReportRedactor.Identity(home: "/Users/\(word("home folder"))", login: word("login"), fullName: "\(word("first name")) \(word("last name"))", machineNames: [word("machine")])
        let collector = BugReportCollector(
            places: .init(state: state, reports: root.appendingPathComponent("Bug Reports"), crashes: [root.appendingPathComponent("crashes")]),
            log: log, identity: identity, now: { Self.now }, snapshot: { _ in
                BugReportSnapshot(live: data, projects: [other, subject], subjectProject: subject, transcript: transcript, hostNames: [], tabs: [.init(id: Self.tab, transcript: transcript.path)])
            })
        let bundle = try await collector.collect(draft)
        let out = root.appendingPathComponent("unzipped-\(UUID().uuidString)")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip"); unzip.arguments = ["-q", bundle.zip.path, "-d", out.path]
        try unzip.run(); unzip.waitUntilExit()
        var files: [String: String] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: out.path) {
            files[name] = String(decoding: try Data(contentsOf: out.appendingPathComponent(name)), as: UTF8.self)
        }
        return files
    }

    // MARK: Writing

    private func text(_ object: Any) -> String { String(decoding: try! JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self) }
    private func json(_ path: String, _ template: Any) throws { place = path; try raw(path, text(marked(template))); place = "" }
    private func lines(_ path: String, _ templates: [[String: Any]]) throws {
        place = path
        let before = (try? String(contentsOf: state.appendingPathComponent(path).standardizedFileURL, encoding: .utf8)) ?? ""
        try raw(path, before + templates.map { text(marked($0)) + "\n" }.joined())
        place = ""
    }
    private func raw(_ path: String, _ text: String) throws {
        let url = state.appendingPathComponent(path).standardizedFileURL
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
