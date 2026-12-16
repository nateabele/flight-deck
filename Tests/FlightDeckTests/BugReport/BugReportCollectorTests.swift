import CryptoKit
import XCTest
@testable import FlightDeck

@MainActor
final class BugReportCollectorTests: XCTestCase {
    private var fixture: BugReportFixture!

    override func setUp() async throws { fixture = try BugReportFixture() }
    override func tearDown() async throws { try? FileManager.default.removeItem(at: fixture.root) }

    /// The bundle as the maintainer gets it: the zip unpacked by a program that is not ours.
    private func unzipped(_ bundle: BugReportBundle) throws -> [String: String] {
        let out = fixture.root.appendingPathComponent("unzipped-\(UUID().uuidString)")
        let unzip = Process()
        unzip.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        unzip.arguments = ["-q", bundle.zip.path, "-d", out.path]
        try unzip.run(); unzip.waitUntilExit()
        XCTAssertEqual(unzip.terminationStatus, 0)
        var files: [String: String] = [:]
        for name in try FileManager.default.contentsOfDirectory(atPath: out.path) {
            files[name] = String(decoding: try Data(contentsOf: out.appendingPathComponent(name)), as: UTF8.self)
        }
        return files
    }

    private func object(_ text: String?) throws -> [String: Any] {
        try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(try XCTUnwrap(text).utf8)) as? [String: Any])
    }

    func testNoCanaryOfAnyKindFromAnySourceReachesTheBundle() async throws {
        let bundle = try await fixture.collector().collect(BugReportFixture.draft(transcript: true))
        let files = try unzipped(bundle)
        XCTAssertGreaterThan(files.count, 10)
        for (name, text) in files {
            for canary in BugReportFixture.canaries where text.contains(canary) || name.contains(canary) {
                let at = text.range(of: canary).map { text[..<$0.lowerBound].suffix(60) + " >>> " + text[$0.lowerBound...].prefix(40) } ?? ""
                XCTFail("\(canary) is in \(name): \(at)")
            }
        }
    }

    func testTheFactsThatDiagnoseSurviveRedaction() async throws {
        let files = try unzipped(try await fixture.collector().collect(BugReportFixture.draft(transcript: true)))
        let said = BugReportFixture.said
        let expected: [String: [String]] = [
            "report.json": ["KEEP-title", "KEEP-description"],
            "swarms.json": [said["banner"]!, said["claim"]!, said["waiting"]!, "project-1-1aa", "project-2-2bb", "\"project-2\"", "\"turnSeen\"", "account-1", "pool-1"],
            "swarm-log.jsonl": [said["spawn"]!, "\"need\""],
            "task-leases.json": ["23400", "project-2|project-2-2bb"],
            "lost-messages.jsonl": [said["detail"]!, "neverDelivered"],
            "live-state.json": ["\"account-1\""],
            "hosts.json": [said["infra"]!, "host-1", "Linux", "\"exited\""],
            "app-log.jsonl": ["fleet listener bound to port 0", "denied CopperDuck an edit of"],
            "crashes.json": [said["symbol"]!, said["asi"]!, "EXC_BREAKPOINT", "start_wqthread", "hang"],
            "intake.json": [said["failure"]!, said["release"]!, "characters>"],
            "intake-rounds.json": ["KEEP-note", said["diagnosis"]!],
            "intake-runs.json": [said["seat"]!, said["stderr"]!, said["result"]!, said["confinement"]!, "\"exitCode\""],
            "intake-plan.md": ["KEEP-plan"],
            "saved-tabs.json": ["overloaded", BugReportFixture.otherTab.uuidString],
            "transcript.jsonl": ["KEEP-transcript"],
        ]
        for (name, words) in expected {
            for word in words { XCTAssertTrue(files[name]?.contains(word) == true, "\(word) is missing from \(name)") }
        }
    }

    func testOnlyTheDraftsIntakeIsRead() async throws {
        var draft = BugReportFixture.draft(intake: false)
        draft.session = nil
        let files = try unzipped(try await fixture.collector().collect(draft))
        XCTAssertTrue(files.keys.filter { $0.hasPrefix("intake") }.isEmpty)
        XCTAssertNil(files["swarm-log.jsonl"])
        XCTAssertNotNil(files["swarms.json"])
        XCTAssertFalse(files.values.joined().contains(BugReportFixture.said["release"]!))
    }

    func testTheTranscriptNeedsThePersonsYesAndKeepsItsEnd() async throws {
        let without = try await fixture.collector().collect(BugReportFixture.draft())
        XCTAssertFalse(without.files.contains { $0.name == "transcript.jsonl" })
        let long = fixture.root.appendingPathComponent("long.jsonl")
        let line = { (n: Int) in "{\"n\":\(n),\"text\":\"\(String(repeating: "word ", count: 200))\"}\n" }
        try Data((0..<8000).map(line).joined().utf8).write(to: long)
        let files = try unzipped(try await fixture.collector(transcript: long).collect(BugReportFixture.draft(transcript: true)))
        let text = try XCTUnwrap(files["transcript.jsonl"])
        XCTAssertLessThan(text.utf8.count, 2_000_001)
        XCTAssertTrue(text.contains("\"n\":7999"))
        XCTAssertFalse(text.contains("\"n\":0,"))
    }

    func testTheManifestSaysWhatIsThereAndWhatIsNot() async throws {
        try Data("{ not json".utf8).write(to: fixture.state.appendingPathComponent("swarms.json"))
        try FileManager.default.removeItem(at: fixture.state.appendingPathComponent("leases.json"))
        try FileManager.default.removeItem(at: fixture.state.appendingPathComponent("reconciler.json"))
        let bundle = try await fixture.collector().collect(BugReportFixture.draft())
        let files = try unzipped(bundle)
        let report = try object(files["report.json"])
        XCTAssertEqual(report["v"] as? Int, 1)
        XCTAssertEqual((report["draft"] as? [String: Any])?["contactGiven"] as? Bool, true)
        XCTAssertNotNil((report["app"] as? [String: Any])?["version"])
        let listed = try XCTUnwrap(report["files"] as? [[String: Any]])
        XCTAssertEqual(Set(listed.compactMap { $0["name"] as? String }), Set(files.keys).subtracting(["report.json"]))
        XCTAssertTrue(listed.allSatisfy { ($0["why"] as? String)?.isEmpty == false })
        let leftOut = try XCTUnwrap(report["leftOut"] as? [String]).joined(separator: "\n")
        XCTAssertTrue(leftOut.contains("swarms.json"), leftOut)
        XCTAssertTrue(leftOut.contains("transcript"), leftOut)
        XCTAssertNil(files["swarms.json"])
        XCTAssertNil(files["task-leases.json"])
        XCTAssertNotNil(files["saved-tabs.json"], "one broken source takes nothing else with it")

        XCTAssertEqual(bundle.files.first?.name, "report.json")
        XCTAssertEqual(Set(bundle.files.map(\.name)), Set(files.keys))
        for file in bundle.files { XCTAssertEqual(file.bytes, files[file.name]?.utf8.count, file.name) }
        let zip = try Data(contentsOf: bundle.zip)
        XCTAssertEqual(bundle.sha256, SHA256.hash(data: zip).map { String(format: "%02x", $0) }.joined())
    }

    /// The maintainer unpacks the zip where agents work.
    func testNoFileInTheZipIsHiddenOrNamedForAnAgentsInstructions() async throws {
        for (name, safe) in ["CLAUDE.md": "file-CLAUDE.md", "agents.md": "file-agents.md", ".env": "file-env", "..x": "file-x", "intake-plan.md": "intake-plan.md"] {
            XCTAssertEqual(BugReportFolder.entryName(name), safe)
        }
        let bundle = try await fixture.collector().collect(BugReportFixture.draft(transcript: true))
        let list = await BugReportProcess.run("/usr/bin/unzip", ["-Z1", bundle.zip.path], seconds: 10)
        let entries = String(decoding: list.output, as: UTF8.self).split(separator: "\n").map(String.init)
        XCTAssertEqual(Set(entries), Set(bundle.files.map(\.name)))
        for entry in entries { XCTAssertEqual(BugReportFolder.entryName(entry), entry) }
    }

    func testAnUnknownIntakeIsALineNotAFailure() async throws {
        var draft = BugReportFixture.draft()
        draft.intake = UUID().uuidString
        let report = try object(try unzipped(try await fixture.collector().collect(draft))["report.json"])
        XCTAssertTrue((report["leftOut"] as? [String])?.contains { $0.contains("planning request") } == true)
    }

    private func size(_ url: URL) -> Int { (try? Data(contentsOf: url).count) ?? 0 }

    /// The conversation first, then the app's log, then the crash reports, each from its oldest end and
    /// never to nothing. What is measured is the archive, since that is what travels.
    func testTheOldestOfTheLeastUsefulIsCutUntilTheReportFits() async throws {
        try fixture.talk(250)
        let log = BugReportFixture.Log(count: 3_000)
        var cut: [Set<String>] = []
        for limit in [20_000_000, 250_000, 85_000, 40_000] {
            let collector = fixture.collector(log: log, target: limit)
            let bundle = try await collector.collect(BugReportFixture.draft(transcript: true))
            XCTAssertNil(bundle.oversized, "over the target is not too big")
            if limit > 80_000 { XCTAssertLessThanOrEqual(size(bundle.zip), limit) }
            let files = try unzipped(bundle), report = try object(files["report.json"])
            let trimmed = report["trimmed"] as? [String] ?? []
            // For its size, that is: in a Debug build the time for redaction can run out on an old line as well.
            cut.append(Set(trimmed.filter { $0.hasSuffix("KB were cut.") || $0.hasSuffix("reports were left out.") }.compactMap { $0.components(separatedBy: ":").first }))
            for file in bundle.files {
                XCTAssertEqual(files[file.name]?.utf8.count, file.bytes, "\(file.name): the size shown is the size sent")
                XCTAssertEqual(file.why.contains("Newest part only"), trimmed.contains { $0.hasPrefix(file.name + ":") && $0.contains("oldest") }, "\(file.name) at \(limit)")
                // The same words in the list inside the archive, with none of them masked.
                XCTAssertEqual((report["files"] as? [[String: Any]])?.first { $0["name"] as? String == file.name }?["why"] as? String, file.name == "report.json" ? nil : file.why)
            }
            XCTAssertTrue(files["transcript.jsonl"]?.contains("record 249 ") == true, "the newest stays, at \(limit)")
            XCTAssertTrue(files["app-log.jsonl"]?.contains("bound to port 2999") == true, "at \(limit)")
            XCTAssertTrue(files["crashes.json"]?.contains("reports") == true, "at \(limit)")
            XCTAssertEqual(files["transcript.jsonl"]?.contains("record 0 "), !isIn("transcript.jsonl", cut), "at \(limit)")
            collector.discard(bundle)
        }
        XCTAssertEqual(cut[0], [])
        XCTAssertEqual(cut[1], ["transcript.jsonl"])
        XCTAssertTrue(cut[2].isSuperset(of: ["transcript.jsonl", "app-log.jsonl"]), "\(cut)")
        XCTAssertTrue(cut[3].isSuperset(of: ["transcript.jsonl", "app-log.jsonl", "crashes.json"]), "\(cut)")
    }
    private func isIn(_ name: String, _ cut: [Set<String>]) -> Bool { cut.last?.contains(name) == true }

    /// A plan is not a log: half of it would mislead. So the person hears which file it is, can look at
    /// it, and takes it out in the Finder as any other.
    /// Between the two limits: the logs give way down to their newest part, and the plan goes whole.
    func testAPlanMayTakeMoreThanTheTargetAndLessThanTheLimit() async throws {
        try fixture.plan(bytes: 900_000)
        try fixture.talk(250)
        let bundle = try await fixture.collector(target: 300_000).collect(BugReportFixture.draft(transcript: true))
        XCTAssertNil(bundle.oversized)
        XCTAssertGreaterThan(size(bundle.zip), 300_000)
        XCTAssertLessThanOrEqual(size(bundle.zip), BugReportSize.bundle)
        XCTAssertGreaterThan(size(bundle.directory.appendingPathComponent("intake-plan.md")), 800_000)
        let talk = bundle.directory.appendingPathComponent("transcript.jsonl")
        XCTAssertTrue((50_000...100_000).contains(size(talk)), "\(size(talk)): its newest part")
        // The planning request's own files are what the report is about, and are left alone.
        for name in ["intake.json", "intake-rounds.json", "intake-estimates.jsonl"] {
            XCTAssertFalse(bundle.files.first { $0.name == name }?.why.contains("part only") ?? true, name)
        }
    }

    func testWhatCannotBeCutIsNamedAndTheRestFitsWithoutIt() async throws {
        try fixture.plan(bytes: 900_000)
        let collector = fixture.collector(target: 200_000, sizeLimit: 300_000), draft = BugReportFixture.draft()
        let big = try await collector.collect(draft)
        XCTAssertEqual(big.oversized, "intake-plan.md")
        let plan = big.directory.appendingPathComponent("intake-plan.md")
        XCTAssertGreaterThan(size(plan), 800_000, "whole, to be looked at")
        try FileManager.default.removeItem(at: plan)
        XCTAssertTrue(collector.wasChanged(big))
        let small = try await collector.collect(draft)
        XCTAssertNil(small.oversized)
        XCTAssertFalse(small.files.contains { $0.name == "intake-plan.md" })
        XCTAssertLessThanOrEqual(size(small.zip), 300_000)
    }

    func testWhatItReadsIsUntouchedAndWhatItWritesIsPrivateAndGoesOnDiscard() async throws {
        func contents() throws -> [String: Data] {
            var all: [String: Data] = [:]
            for case let url as URL in try XCTUnwrap(FileManager.default.enumerator(at: fixture.state, includingPropertiesForKeys: nil)) {
                if let data = try? Data(contentsOf: url) { all[url.path] = data }
            }
            return all
        }
        let before = try contents()
        let collector = fixture.collector()
        let bundle = try await collector.collect(BugReportFixture.draft())
        XCTAssertEqual(before, try contents())
        for url in [fixture.reports, bundle.directory, bundle.directory.deletingLastPathComponent()] {
            let mode = try FileManager.default.attributesOfItem(atPath: url.path)[.posixPermissions] as? Int
            XCTAssertEqual(mode, 0o700, url.path)
        }
        collector.discard(bundle)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.reports.path), [])
    }

    /// Collecting only prepares what a person then decides about, so it makes no network call. The
    /// first half sees any URL load; the second covers what `URLProtocol` cannot (raw sockets, and a
    /// host-name lookup, which is a DNS query).
    func testCollectingMakesNoNetworkCall() async throws {
        final class Spy: URLProtocol {
            nonisolated(unsafe) static var seen: [URL] = []
            override class func canInit(with request: URLRequest) -> Bool { request.url.map { seen.append($0) }; return false }
        }
        URLProtocol.registerClass(Spy.self)
        defer { URLProtocol.unregisterClass(Spy.self) }
        _ = try await fixture.collector().collect(BugReportFixture.draft(transcript: true))
        XCTAssertEqual(Spy.seen, [])

        let sources = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .appendingPathComponent("../../../Sources/FlightDeck/BugReport").standardizedFileURL
        for name in try FileManager.default.contentsOfDirectory(atPath: sources.path) where name != "BugReportSender.swift" {
            let code = try String(contentsOf: sources.appendingPathComponent(name), encoding: .utf8)
                .replacingOccurrences(of: "//.*", with: "", options: .regularExpression)
            // The wiring names the sender and calls nothing.
            let uses = name == "BugReportWiring.swift" ? [] : [#"BugReportSender\("#]
            for use in ["URLSession", "URLRequest", "NWConnection", "import Network", #"\.hostName\b"#, #"\bHost\.current"#, "getaddrinfo"] + uses {
                XCTAssertNil(code.range(of: use, options: .regularExpression), "\(name) uses \(use)")
            }
        }
    }

    func testDiscardNeverDeletesOutsideItsOwnFolder() async throws {
        let mine = fixture.state
        fixture.collector().discard(BugReportBundle(directory: mine, files: [], zip: mine.appendingPathComponent("x.zip"), sha256: ""))
        XCTAssertTrue(FileManager.default.fileExists(atPath: mine.appendingPathComponent("sessions.json").path))
    }

    func testReportsOlderThanAWeekAreDeleted() async throws {
        let bundle = try await fixture.collector().collect(BugReportFixture.draft())
        let folder = bundle.directory.deletingLastPathComponent()
        let made = Date()
        BugReportCollector.prune(fixture.reports, now: made.addingTimeInterval(6 * 86_400))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.path))
        BugReportCollector.prune(fixture.reports, now: made.addingTimeInterval(8 * 86_400))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
    }

    /// The server gets the words beside the zip and mails them on: the same words, as carefully redacted.
    func testTheWordsThatGoBesideTheFilesAreRedactedAsTheFilesAre() async throws {
        let bundle = try await fixture.collector().collect(BugReportFixture.draft())
        for text in [bundle.title, bundle.description] {
            for canary in BugReportFixture.canaries { XCTAssertFalse(text.contains(canary), "\(canary): \(text)") }
        }
        let draft = try XCTUnwrap(try object(try unzipped(bundle)["report.json"])["draft"] as? [String: Any])
        XCTAssertEqual(draft["title"] as? String, bundle.title)
        XCTAssertEqual(draft["description"] as? String, bundle.description)
        XCTAssertTrue(bundle.title.hasPrefix("KEEP-title"))
    }

    // MARK: One gathering, many bundles

    /// What was sent stays a set of files on disk, so compare what is in them.
    private func contents(_ bundle: BugReportBundle) throws -> [String: Data] {
        try Dictionary(uniqueKeysWithValues: bundle.files.map { ($0.name, try Data(contentsOf: bundle.directory.appendingPathComponent($0.name))) })
    }

    func testOnlyTheFirstCollectGathersAndTheRestRewriteTheWords() async throws {
        let log = BugReportFixture.Log(count: 2000)
        let collector = fixture.collector(log: log)
        var draft = BugReportFixture.draft()
        let first = try await collector.collect(draft), before = try contents(first)
        collector.discard(first)

        let start = Date()
        draft.title = "KEEP-second-title"
        let second = try await collector.collect(draft), after = try contents(second)
        XCTAssertLessThan(Date().timeIntervalSince(start), 1)
        XCTAssertEqual(before.filter { $0.key != "report.json" }, after.filter { $0.key != "report.json" })
        XCTAssertTrue(String(decoding: try XCTUnwrap(after["report.json"]), as: UTF8.self).contains("KEEP-second-title"))
        XCTAssertNotEqual(first.sha256, second.sha256)
        collector.discard(second)

        draft.includesTranscript = true
        let third = try await collector.collect(draft)
        XCTAssertEqual(Set(third.files.map(\.name)), Set(after.keys).union(["transcript.jsonl"]))
        collector.discard(third)
        draft.includesTranscript = false
        let fourth = try await collector.collect(draft)
        XCTAssertEqual(Set(fourth.files.map(\.name)), Set(after.keys))
        XCTAssertEqual(log.reads.count, 1)
    }

    /// Typing cancels the collection under way. What it was waiting for goes on, for the next one.
    func testACancelledCollectLeavesTheGatheringForTheNext() async throws {
        let log = SlowLog()
        let collector = fixture.collector(log: log)
        let typed = Task { try await collector.collect(BugReportFixture.draft()) }
        while log.reads.count == 0 { try await Task.sleep(for: .milliseconds(5)) }
        typed.cancel()
        let bundle = try await collector.collect(BugReportFixture.draft())
        XCTAssertGreaterThan(bundle.files.count, 5)
        XCTAssertEqual(log.reads.count, 1)
        let result = await typed.result
        XCTAssertThrowsError(try result.get())
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: fixture.reports.path).count, 1)
    }

    private struct SlowLog: BugReportLogReading {
        let reads = BugReportFixture.Log.Counter()
        func read() async -> (lines: [Data], notes: [String]) {
            reads.add()
            try? await Task.sleep(for: .milliseconds(300))
            return ([], [])
        }
    }

    /// What a person deletes or edits in the Finder is their last word on it, through every later change.
    func testAFileThePersonRemovedStaysOutAndAnEditedOneStaysEdited() async throws {
        let collector = fixture.collector()
        var draft = BugReportFixture.draft(transcript: true)
        let first = try await collector.collect(draft)
        XCTAssertFalse(collector.wasChanged(first))
        try FileManager.default.removeItem(at: first.directory.appendingPathComponent("intake-plan.md"))
        try FileManager.default.removeItem(at: first.directory.appendingPathComponent("transcript.jsonl"))
        try Data("{\"swarms\":[{\"banner\":\"Connection reset by peer \(BugReportFixture.poison.prefix(60))\"}]}".utf8).write(to: first.directory.appendingPathComponent("swarms.json"))
        try Data("Finder's own".utf8).write(to: first.directory.appendingPathComponent(".DS_Store"))
        XCTAssertTrue(collector.wasChanged(first))
        collector.discard(first)

        draft.title = "another"
        let second = try await collector.collect(draft), files = try unzipped(second)
        XCTAssertFalse(collector.wasChanged(second))
        XCTAssertNil(files["intake-plan.md"])
        XCTAssertNil(files["transcript.jsonl"])
        XCTAssertNil(files[".DS_Store"])
        XCTAssertFalse(files.values.joined().contains("KEEP-plan"))
        XCTAssertTrue(files["swarms.json"]?.contains("Connection reset by peer") == true)
        XCTAssertFalse(files["swarms.json"]?.contains(BugReportFixture.said["banner"]!) == true)
        let report = try object(files["report.json"])
        XCTAssertTrue((report["leftOut"] as? [String])?.contains("intake-plan.md: the person removed it.") == true)
        XCTAssertTrue((report["trimmed"] as? [String])?.contains("swarms.json: the person edited it.") == true)

        // Deleted under the sheet and followed by typing, with no press of Send between.
        try FileManager.default.removeItem(at: second.directory.appendingPathComponent("crashes.json"))
        collector.discard(second)
        let third = try await collector.collect(draft)
        XCTAssertFalse(third.files.contains { $0.name == "crashes.json" })
        for file in third.files { try FileManager.default.removeItem(at: third.directory.appendingPathComponent(file.name)) }
        collector.discard(third)
        do { _ = try await collector.collect(draft); XCTFail("an empty report") } catch {
            XCTAssertEqual(error as? BugReportError, .refused("You removed every file, so there is nothing to send. Try again gathers them anew."))
        }
    }

    /// The sheet's sentence about names is read off these, so they must be all the files where anyone's
    /// own words stay. In the others only the app's sentences do.
    /// Neither may leave the sheet with a Try again that can never work.
    func testAChangedArchiveOrADeletedFolderIsGatheredAfresh() async throws {
        let log = BugReportFixture.Log(), collector = fixture.collector(log: log), draft = BugReportFixture.draft()
        let first = try await collector.collect(draft)
        try Data("another archive".utf8).write(to: first.zip)
        XCTAssertTrue(collector.wasChanged(first), "the archive is what goes")
        collector.discard(first)
        let second = try await collector.collect(draft)
        XCTAssertEqual(second.files.map(\.name), first.files.map(\.name))
        XCTAssertFalse(collector.wasChanged(second))

        try FileManager.default.removeItem(at: second.directory)
        XCTAssertTrue(collector.wasChanged(second))
        collector.discard(second)
        do { _ = try await collector.collect(draft); XCTFail("an empty report") } catch {
            XCTAssertEqual(error as? BugReportError, .refused("You removed every file, so there is nothing to send. Try again gathers them anew."))
        }
        let third = try await collector.collect(draft)
        XCTAssertEqual(third.files.map(\.name), first.files.map(\.name))
        XCTAssertEqual(log.reads.count, 2, "the second gathering is a new one")
    }

    func testTheFilesThatQuotePeopleAreNamed() async throws {
        let bundle = try await fixture.collector().collect(BugReportFixture.draft(transcript: true))
        let quotes = Dictionary(uniqueKeysWithValues: bundle.files.compactMap { file in file.quotes.map { (file.name, $0) } })
        XCTAssertEqual(quotes, ["intake-plan.md": "the plan", "intake-rounds.json": "the planning notes", "transcript.jsonl": "the conversation"])
        XCTAssertEqual(BugReportWords.namesStay(bundle.files.compactMap(\.quotes)).hasPrefix("Names or private details inside your title and description, the planning notes, the plan and the conversation may remain"), true)
        // What was asked for, the answers and the tasks' texts are only counted.
        let intake = try XCTUnwrap(try contents(bundle)["intake.json"]).map { $0 }
        for word in ["KEEP-intent", "KEEP-question", "KEEP-answer", "KEEP-op", "KEEP-description"] { XCTAssertNil(Data(intake).range(of: Data(word.utf8)), word) }
        let plain = try await fixture.collector().collect(BugReportFixture.draft(intake: false))
        XCTAssertEqual(plain.files.compactMap(\.quotes), [])
    }

    /// Found in a real report: a project called by a word of the dictionary was left as that word, and
    /// inside `trellis-contracts`, the folder beside it.
    func testAProjectNamedWithAWordOfTheDictionaryIsALabelEverywhere() async throws {
        let iso = "2026-12-15T15:00:00Z", project = "/Users/quillon/work/trellis"
        let said = "trellis waits, trellis-contracts and Trellis_contracts too; task trellis-4f2 of trellis-contracts-9ab is in \(project)/src/x.ts"
        let swarm: [String: Any] = ["id": UUID().uuidString, "project": project, "banner": said, "ranking": ["trellis-4f2", "trellis-contracts-9ab"], "waiting": [["task": "trellis-4f2", "reason": said]],
                                    "claimFailures": ["trellis-4f2": ["reason": said, "until": iso]], "filter": ["tasks": ["trellis-4f2"]], "agents": [["agentName": "BlueLake", "task": "trellis-4f2", "state": "working", "config": said]]]
        func text(_ object: Any) throws -> String { String(decoding: try JSONSerialization.data(withJSONObject: object), as: UTF8.self) }
        try fixture.raw("state/swarms.json", try text(["swarms": [swarm]]))
        try fixture.raw("state/intakes/\(BugReportFixture.intake.uuidString)/work/plan.md", said)
        var draft = BugReportFixture.draft(transcript: true)
        draft.title = "trellis is stuck"; draft.description = said
        let bundle = try await fixture.collector(log: SaidLog(line: said)).collect(draft)
        let files = try unzipped(bundle)
        for (name, text) in files { XCTAssertNil(text.range(of: "trellis", options: .caseInsensitive), "\(name): \(text.range(of: "trellis", options: .caseInsensitive).map { text[$0.lowerBound...].prefix(60) } ?? "")") }
        XCTAssertNil((bundle.title + bundle.description).range(of: "trellis", options: .caseInsensitive))
        XCTAssertNotNil(bundle.title.range(of: #"^project-\d is stuck$"#, options: .regularExpression), bundle.title)
        for name in ["swarms.json", "app-log.jsonl", "intake-plan.md"] { XCTAssertTrue(files[name]?.contains("project-") == true, name) }
    }

    private struct SaidLog: BugReportLogReading {
        let line: String
        func read() async -> (lines: [Data], notes: [String]) {
            ([try! JSONSerialization.data(withJSONObject: ["timestamp": "2026-12-15 09:00:00.100000-0600", "category": "swarm", "messageType": "Error", "processID": 9, "eventMessage": line])], [])
        }
    }

    // MARK: The log's limit

    /// A program that writes a line and then hangs, as `log show` does over a large store.
    private func slowTool() throws -> String {
        let line = #"{"eventMessage":"fleet listener bound to port 7","category":"c"}"#
        try fixture.raw("slow-log", "#!/bin/sh\necho '\(line)'\nexec sleep 30\n")
        let path = fixture.root.appendingPathComponent("slow-log").path
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: path)
        return path
    }

    func testTheLogIsReadForAtMostItsLimitAndTheReportSaysWhatIsMissing() async throws {
        XCTAssertEqual(BugReportUnifiedLog().budget, 15)
        let log = BugReportUnifiedLog(budget: 1, tool: try slowTool()), start = Date()
        let bundle = try await fixture.collector(log: log).collect(BugReportFixture.draft())
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
        let files = try unzipped(bundle)
        XCTAssertTrue(files["app-log.jsonl"]?.contains("bound to port 7") == true, "what was read by then is kept")
        let trimmed = try XCTUnwrap(try object(files["report.json"])["trimmed"] as? [String])
        XCTAssertTrue(trimmed.contains("app-log.jsonl: reading the log took longer than 1 seconds, so the part from 1 to 0 hours ago is incomplete."), "\(trimmed)")
    }

    func testClosingTheSheetStopsReadingTheLog() async throws {
        let collector = fixture.collector(log: BugReportUnifiedLog(budget: 20, tool: try slowTool())), start = Date()
        let collecting = Task { try await collector.collect(BugReportFixture.draft()) }
        try await Task.sleep(for: .milliseconds(500))
        collector.finish()
        let result = await collecting.result
        XCTAssertThrowsError(try result.get())
        XCTAssertLessThan(Date().timeIntervalSince(start), 6)
    }
}
