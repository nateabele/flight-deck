import Foundation
import XCTest
@testable import FlightDeck

/// A Mac with one of everything the collector reads, each holding one of every kind of private
/// thing. `canaries` is what must never come out again; the `KEEP-…` words, where people's own words
/// stay, and `said`, where only the app's sentences do, are what must.
struct BugReportFixture {
    static let intake = UUID(uuidString: "11111111-1111-4111-8111-111111111111")!
    static let otherIntake = UUID(uuidString: "22222222-2222-4222-8222-222222222222")!
    static let swarm = UUID(uuidString: "33333333-3333-4333-8333-333333333333")!
    static let otherSwarm = UUID(uuidString: "44444444-4444-4444-8444-444444444444")!
    static let tab = UUID(uuidString: "55555555-5555-4555-8555-555555555555")!
    static let otherTab = UUID(uuidString: "66666666-6666-4666-8666-666666666666")!
    static let accountID = UUID(uuidString: "77777777-7777-4777-8777-777777777777")!
    static let subject = "/Users/quillon/Clients/Zephyrine/app"
    static let other = "/Users/quillon/Clients/Ostrander/ostrander-portal"
    static let now = Date(timeIntervalSince1970: 1_797_350_000)

    static let privateThings: [String: String] = [
        "apiKey": "sk-ant-api03-CANARYaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "github": "ghp_CANARYbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb",
        "aws": "AKIACANARYCCCCCCCCCC",
        "slack": "xoxb-1234567890-CANARYslack",
        "jwt": "eyJCANARYaaaaaaaaaaaaaaaaaaa.eyJCANARYbbbbbbbbbbbbbb.CANARYsig",
        "password": "password=CANARYhunter2",
        "env": "STRIPE_SETTING=CANARYenvvalue",
        "urlLogin": "https://bob:CANARYurlpass@example.com/x",
        "urlToken": "https://example.com/cb?code=CANARYquery",
        "remote": "git@github.com:CANARYorg/CANARYrepo.git",
        "email": "CANARYmail@corp.example.com",
        "ip4": "10.98.76.54", "ip6": "2001:db8:85a3::8a2e:370:7334",
        "machine": "Quillons-Laptop", "host": "bigbox", "tailnet": "devbox.tail9876.ts.net",
        "login": "quillon", "name": "Quillon Vantresca",
        "project": "/Users/quillon/Clients/Ostrander/ostrander-portal/src/CANARYfile.ts",
        "account": "Vandelay Group",
        "document": "/Users/quillon/Documents/CANARY Papers/plan.md",
    ]
    /// What to grep for: the private part of each thing above, and words that live only where the
    /// report has no business looking.
    static let canaries = ["CANARY", "10.98.76.54", "2001:db8", "Quillon", "quillon", "Vantresca", "bigbox", "tail9876",
                           "Ostrander", "ostrander", "ostr-", "/Users/", "corp.example", "ELSEWHERE", "Vandelay", accountID.uuidString]
    /// Sentences of the app's and errors it knows, one for each field that holds such.
    static let said = ["waiting": "no execution block", "banner": "3 launches in a row failed for", "claim": "Connection refused", "spawn": "Could not start a Codex session", "detail": "the session never took the prompt",
                       "infra": "Permission denied", "asi": "Unexpectedly found nil while unwrapping an Optional value", "symbol": "submitPrompt", "failure": "exited 1", "release": "Host key verification failed",
                       "diagnosis": "API Error: 529", "seat": "stream disconnected before completion", "stderr": "No such file or directory", "result": "Prompt is too long", "confinement": "Operation not permitted"]
    static let pem = "-----BEGIN RSA PRIVATE KEY-----\nCANARYpem\n-----END RSA PRIVATE KEY-----"
    static var poison: String { privateThings.sorted { $0.key < $1.key }.map(\.value).joined(separator: " ; ") + " ; " + pem + " ; " }

    let root: URL
    var state: URL { root.appendingPathComponent("state") }
    var reports: URL { root.appendingPathComponent("Bug Reports") }
    var crashes: URL { root.appendingPathComponent("crashes") }
    var transcript: URL { root.appendingPathComponent("transcript.jsonl") }

    init() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("bug-report-\(UUID().uuidString)")
        let p = Self.poison
        let iso = "2026-12-15T15:00:00Z"
        func elsewhere(_ word: String) -> String { "ELSEWHERE \(word) \(p)" }

        try write("state/sessions.json", [
            "sessionCounter": 4, "selectedSessionID": Self.tab.uuidString, "owner": ["pid": 1, "procStart": 2],
            "projects": [["path": Self.subject, "isCollapsed": false], ["path": Self.other, "isCollapsed": true]],
            "sessions": [
                ["id": Self.tab.uuidString, "title": elsewhere("title"), "agent": "claude", "activity": "waiting", "intake": Self.intake.uuidString,
                 "workingDirectory": Self.subject, "transcriptDirectory": Self.subject, "unknownLaterField": elsewhere("field")],
                ["id": Self.otherTab.uuidString, "title": elsewhere("title"), "agent": "codex", "activity": "busy",
                 "workingDirectory": Self.other, "transcriptPath": "\(Self.other)/CANARY.jsonl",
                 "apiError": ["kind": "overloaded", "isTransient": true]],
            ],
        ])
        func swarm(_ id: UUID, _ project: String, _ intake: UUID, _ task: String) -> [String: Any] {
            ["id": id.uuidString, "project": project, "cap": 3, "state": "running", "createdAt": iso, "lane": ["main": true],
             "filter": ["intake": intake.uuidString, "tasks": [task]], "ranking": [task],
             "waiting": [["task": task, "reason": Self.said["waiting"]!]], "unroutable": [], "waitingOn": [id == Self.swarm ? "KEEP-gate-title \(p)" : elsewhere("gate title")],
             "banner": "\(Self.said["banner"]!) \(p)", "claimFailures": [task: ["reason": "\(Self.said["claim"]!) \(p)", "wait": 60, "until": iso]],
             "agents": [["agentName": "BlueLake", "session": (id == Self.swarm ? Self.tab : Self.otherTab).uuidString, "task": task, "state": "working", "stateSince": iso,
                         "turnSeen": false, "block": elsewhere("block"), "owedNotice": elsewhere("notice"),
                         "lease": ["id": UUID().uuidString, "pool": "pool-1", "account": ["id": Self.accountID.uuidString, "harness": "claude", "label": "Vandelay Group"]]]]]
        }
        try write("state/swarms.json", ["v": 2, "swarms": [swarm(Self.swarm, Self.subject, Self.intake, "zeph-1aa"),
                                                           swarm(Self.otherSwarm, Self.other, Self.otherIntake, "ostr-2bb")]])
        try lines("state/swarm-log/\(Self.swarm.uuidString).jsonl", [
            ["at": iso, "kind": "spawnFailed", "detail": "\(Self.said["spawn"]!) \(p)"],
            ["at": iso, "kind": "need", "task": "zeph-1aa", "detail": "KEEP-need \(p)"],
        ], tail: "{\"at\":\"half a li")
        try lines("state/swarm-log/\(Self.otherSwarm.uuidString).jsonl", [["at": iso, "kind": "error", "detail": elsewhere("log")]])
        try write("state/leases.json", ["v": 1, "leases": [Self.tab.uuidString: ["alerted": false, "state": ["task": "ostr-2bb", "failing": 23400]]]])
        try write("state/reconciler.json", ["v": 1, "unstaffedSince": [Self.intake.uuidString: iso], "orphanSince": ["\(Self.other)|ostr-2bb": iso]])
        try lines("state/lost-messages.jsonl", [
            ["outcome": "dispatched", "receivedAt": iso, "project": Self.other, "detail": "\(Self.said["detail"]!) \(p)",
             "report": ["stage": "neverDelivered", "session": Self.tab.uuidString, "textLength": 9, "textPreview": elsewhere("preview"), "activity": "idle"]],
        ])
        try write("state/hosts.json", ["version": 1, "hosts": [
            ["slot": UUID().uuidString, "name": "bigbox", "serviceName": "bigbox CANARY", "endpoints": ["10.98.76.54:47410"], "platform": "Linux", "pairedAt": iso]]])
        try write("state/infra.json", ["version": 1, "machines": [
            ["name": "CANARYmachine", "repoRoot": Self.other, "cloud": "aws", "region": "us-east-1", "instanceType": "c7a.large", "state": "failed",
             "failure": "\(Self.said["infra"]!) \(p)", "address": "10.98.76.54", "allowCIDR": "10.98.76.54/32", "instanceID": "i-CANARY", "onOnlineCommand": elsewhere("cmd")]]])
        try write("state/delegation.json", ["next": 2, "runs": [
            ["id": "r1", "host": "bigbox", "state": "exited", "status": 1, "startedAt": iso, "kind": "run", "command": elsewhere("command"),
             "request": ["cwd": Self.other, "env": ["A": "CANARY"], "command": [elsewhere("argv")]], "owner": Self.tab.uuidString]]])
        // Never read: each would be a canary in the bundle if a folder were copied wholesale.
        for name in ["seed-keys/CANARY/key", "peers/x.json", "backups/b.json", "delegation/r1/output", "agent-containers/a", "search-index.sqlite"] {
            try raw("state/\(name)", elsewhere(name))
        }

        for (id, project, word) in [(Self.intake, Self.subject, "KEEP"), (Self.otherIntake, Self.other, "ELSEWHERE")] {
            let base = "state/intakes/\(id.uuidString)"
            try write("\(base)/intake.json", [
                "id": id.uuidString, "projectPath": project, "createdAt": iso, "state": "failed", "intent": "\(word)-intent \(p)", "title": "\(word) title",
                "failure": "\(word) Claude \(Self.said["failure"]!): \(p)", "rawFailureOutput": "\(word)-raw \(p)", "namedPaths": [Self.other],
                "exchanges": [["questions": ["\(word)-question \(p)"], "answers": ["\(word)-answer \(p)"]]],
                "changeSet": ["ops": [["op": "create", "tempId": "a1", "title": "\(word)-op \(p)", "description": "\(word)-description \(p)"]]],
                "release": ["releasedAt": iso, "appliedSteps": 1, "idMap": ["a1": id == Self.intake ? "zeph-1aa" : "ostr-2bb"], "error": "\(word) \(Self.said["release"]!) \(p)"],
                "swarmIDs": [(id == Self.intake ? Self.swarm : Self.otherSwarm).uuidString], "laterField": "CANARY",
            ])
            try write("\(base)/tape.json", ["status": "failed", "target": 3, "checkpoints": [
                ["id": 1, "stage": "draft", "round": 0, "record": ["note": "\(word)-note \(p)", "slots": [["role": "drafter", "status": "failed",
                    "diagnosis": ["category": "rateLimited", "detail": "\(word) \(Self.said["diagnosis"]!) \(p)"]]]]]]])
            try raw("\(base)/work/plan.md", "# \(word)-plan\n\(p)\n")
            let seat = "\(base)/runs/draft-0-drafter-0"
            try write("\(seat)/run.json", ["pid": 12, "exitCode": 1, "started": 1, "finished": 2, "confinementNote": "\(word) \(Self.said["confinement"]!) \(p)"])
            try write("\(seat)/activity.json", ["harness": "claude", "startedAt": 1, "actionCount": 5, "error": "\(word) \(Self.said["seat"]!) \(p)",
                                                "headline": "CANARY headline", "files": [["path": "CANARY.swift"]]])
            try raw("\(seat)/stderr", "\(word) \(Self.said["stderr"]!) \(p)")
            try lines("\(seat)/stdout", [["type": "assistant", "message": "CANARY source code"],
                                         ["type": "result", "subtype": "error_during_execution", "is_error": true, "result": "\(word) \(Self.said["result"]!) \(p)"]])
            try write("\(base)/accounts.json", ["agents": ["claude": ["accountID": Self.accountID.uuidString, "home": "/Users/quillon/.claude-CANARY", "label": "Vandelay Group"]]])
            let done = "\(base)/runs/draft-0-drafter-1"
            try write("\(done)/run.json", ["exitCode": 0])
            try lines("\(done)/stdout", [["type": "result", "is_error": false, "result": "CANARY the finished work"]])
            try lines("\(base)/commands.jsonl", [["seq": 1, "command": ["kind": "start", "text": "CANARY text"]]])
            try lines("\(base)/estimate-history.jsonl", [["at": iso, "task": "zeph-1aa", "from": 10, "to": 20, "basis": "agent", "source": "reestimate"]])
        }

        let header = #"{"app_name":"Flight Deck","timestamp":"2026-12-15 09:00:00.00 -0600","bug_type":"309","app_version":"0.3.4"}"#
        let body: [String: Any] = [
            "procName": "Flight Deck", "procPath": "/Users/quillon/CANARY/Flight Deck", "crashReporterKey": "CANARYkey", "userID": 501,
            "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP"], "faultingThread": 0, "modelCode": "Mac17,6",
            "asi": ["libswiftCore.dylib": ["\(Self.said["asi"]!) \(p)"]],
            "threads": [["triggered": true, "queue": "main", "frames": [["imageIndex": 0, "imageOffset": 12, "symbol": Self.said["symbol"]!, "sourceFile": "/Users/quillon/CANARY/x.swift"]]]],
            "usedImages": [["name": "Flight Deck", "uuid": "U-1", "path": "/Users/quillon/CANARY/Flight Deck"]],
        ]
        let bodyText = String(decoding: try JSONSerialization.data(withJSONObject: body), as: UTF8.self)
        try raw("crashes/Flight Deck-2026-12-15-090000.ips", header + "\n" + bodyText)
        try raw("crashes/OtherApp-2026-12-15-090000.ips", header + "\nCANARY")
        try raw("crashes/Flight Deck_2026-12-15-010000_Quillons-Laptop.diag", """
        Command:          Flight Deck
        Path:             /Users/quillon/CANARY/Flight Deck
        Event:            hang
        Duration:         12.00s
        Heaviest stack for the target process:
          106  start_wqthread + 8 (libsystem_pthread.dylib + 7184) [0x18367cc10]
        CANARY a line nobody listed
        """)

        var talk: [[String: Any]] = (0..<40).map { ["type": "user", "message": ["content": "old line \($0)"]] }
        talk.append(["type": "assistant", "message": ["content": [["type": "text", "text": "KEEP-transcript \(p)"], ["type": "thinking", "thinking": "t", "signature": "CANARYsignature"]]]])
        try lines("transcript.jsonl", talk)
        for case let file as URL in FileManager.default.enumerator(at: crashes, includingPropertiesForKeys: nil)! {
            try FileManager.default.setAttributes([.modificationDate: Self.now.addingTimeInterval(-3600)], ofItemAtPath: file.path)
        }
    }

    /// Words nobody can compress much, and no rule takes for a key or a name.
    static func noise(_ bytes: Int, seed: UInt64) -> String {
        var state = seed, out = ""
        out.reserveCapacity(bytes + 16)
        while out.utf8.count < bytes {
            for _ in 0..<6 {
                state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
                out.unicodeScalars.append(Unicode.Scalar(UInt8(97 + (state >> 33) % 26)))
            }
            out += out.utf8.count % 91 < 7 ? "\n" : " "
        }
        return out
    }

    /// A conversation of `count` records, each with its number in it.
    func talk(_ count: Int, bytes: Int = 2_000) throws {
        try lines("transcript.jsonl", (0..<count).map { ["type": "user", "message": ["content": "record \($0) " + Self.noise(bytes, seed: UInt64($0 + 1))]] })
    }
    func plan(bytes: Int) throws {
        try raw("state/intakes/\(Self.intake.uuidString)/work/plan.md", "# Plan\n" + Self.noise(bytes, seed: 99))
    }

    struct Log: BugReportLogReading {
        var count = 3
        var reads = Counter()
        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var _count = 0
            var count: Int { lock.withLock { _count } }
            func add() { lock.withLock { _count += 1 } }
        }
        func read() async -> (lines: [Data], notes: [String]) {
            reads.add()
            let lines = (0..<count).map { n in
                try! JSONSerialization.data(withJSONObject: [
                    "timestamp": "2026-12-15 09:00:00.\(100000 + n)-0600", "category": n == 1 ? "locks" : "swarm", "messageType": "Error",
                    "processImagePath": "/Users/quillon/CANARY/Flight Deck", "processID": 9, "formatString": "CANARYformat",
                    "eventMessage": n == 1 ? "denied CopperDuck an edit of CANARY.txt: held by src/CANARY/x.ts" : "fleet listener bound to port \(n) \(BugReportFixture.poison)",
                ])
            }
            return (lines, [])
        }
    }

    @MainActor func collector(log: any BugReportLogReading = Log(), target: Int? = nil, sizeLimit: Int? = nil, transcript: URL? = nil) -> BugReportCollector {
        var identity = BugReportRedactorTests.identity
        identity.hosts = [:]; identity.projects = [] // the collector finds these itself
        let live = try! JSONSerialization.data(withJSONObject: ["tabs": [["id": Self.tab.uuidString, "project": Self.other, "account": Self.accountID.uuidString]],
                                                                             "accounts": [["id": Self.accountID.uuidString, "agent": "claude"]]])
        let transcript = transcript ?? self.transcript
        return BugReportCollector(
            places: .init(state: state, reports: reports, crashes: [crashes]), log: log, identity: identity, target: target ?? BugReportSize.target, sizeLimit: sizeLimit ?? BugReportSize.bundle,
            now: { Self.now }, snapshot: { draft in
                BugReportSnapshot(live: live, projects: [Self.other, Self.subject], subjectProject: Self.subject,
                                  transcript: draft.session == nil ? nil : transcript, hostNames: ["bigbox"],
                                  accounts: [.init(id: Self.accountID.uuidString, label: "account-1", names: ["Vandelay Group"])],
                                  tabs: [.init(id: Self.tab, transcript: transcript.path)])
            })
    }

    static func draft(intake: Bool = true, transcript: Bool = false) -> BugReportDraft {
        BugReportDraft(kind: .bug, area: .tasks, title: "KEEP-title \(poison)", description: "KEEP-description \(poison)", session: tab,
                       intake: intake ? Self.intake.uuidString : nil, includesTranscript: transcript, contact: "CANARYcontact@example.com")
    }

    private func write(_ path: String, _ object: Any) throws {
        try raw(path, String(decoding: try JSONSerialization.data(withJSONObject: object, options: .sortedKeys), as: UTF8.self))
    }
    private func lines(_ path: String, _ objects: [[String: Any]], tail: String = "") throws {
        try raw(path, try objects.map { String(decoding: try JSONSerialization.data(withJSONObject: $0), as: UTF8.self) + "\n" }.joined() + tail)
    }
    func raw(_ path: String, _ text: String) throws {
        let url = root.appendingPathComponent(path)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data(text.utf8).write(to: url)
    }
}
