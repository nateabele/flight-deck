import XCTest

/// Flight Deck has its own file locks, and nothing may use Agent Mail (`am`) again. Two files still
/// name it, because they retire the hooks it left in the projects' repositories.
final class NoAgentMailTests: XCTestCase {
    private static let folders = ["Sources", "scripts", "Resources"]
    private static let allowed: Set<String> = [
        "Sources/IntakeKit/FlightControl/Hooks/AgentMailHooks.swift",
        "Sources/FlightDeck/FlightControl/HookCutover.swift",
    ]

    private struct NothingToScan: Error { let folder: String }

    /// Every line that names Agent Mail, as `path:line: text`, and the files it is in. A folder with
    /// nothing in it to read is an error, and so is a file that cannot be read: neither is clean.
    private func scan(_ root: URL, _ folders: [String] = folders) throws -> (lines: [String], files: Set<String>) {
        let name = try NSRegularExpression(
            pattern: #"agent[-_ ]?mail|(?-i:(?<![a-z])amPath|AmPath)|(?-i:"am")|`am`|\bbin/am\b|\bam/br\b|discovery-init|file_reservations|\bam (guard|macros|mail|agents|reservations)\b"#,
            options: .caseInsensitive)
        func names(_ text: String) -> Bool { name.firstMatch(in: text, range: NSRange(location: 0, length: (text as NSString).length)) != nil }
        var lines: [String] = [], files: Set<String> = []
        for folder in folders {
            let base = root.appendingPathComponent(folder, isDirectory: true)
            var read = 0
            // Other people's code: one file, and the packages a build installs. And the scripts' own logs,
            // where a build names every file it compiles, this one included.
            for path in try FileManager.default.subpathsOfDirectory(atPath: base.path).sorted()
            where !path.hasSuffix(".min.js") && !path.hasSuffix(".log") && !path.contains("node_modules/") {
                let file = base.appendingPathComponent(path)
                // Not a folder, and not a link, whose file is in the walk or is none of ours.
                guard try file.resourceValues(forKeys: [.isRegularFileKey]).isRegularFile == true else { continue }
                let data = try Data(contentsOf: file)
                // A picture, say.
                guard !data.prefix(8192).contains(0) else { continue }
                read += 1
                let text = String(decoding: data, as: UTF8.self)
                guard names(text) else { continue }
                files.insert("\(folder)/\(path)")
                for (index, line) in text.components(separatedBy: "\n").enumerated() where names(line) {
                    lines.append("\(folder)/\(path):\(index + 1): \(line.trimmingCharacters(in: .whitespaces))")
                }
            }
            guard read > 0 else { throw NothingToScan(folder: folder) }
        }
        return (lines, files)
    }

    func testNothingUsesAgentMail() throws {
        // The test Mac has the checkout at the path it was built at.
        let root = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("../..").standardizedFileURL
        let found = try scan(root)
        let offenses = found.lines.filter { line in !Self.allowed.contains { line.hasPrefix($0 + ":") } }
        XCTAssertEqual(offenses, [], "\n" + offenses.joined(separator: "\n"))
        // That it finds these is how we know it reads the sources at all.
        XCTAssertEqual(found.files.intersection(Self.allowed), Self.allowed)
    }

    func testItFindsEachSpelling() throws {
        let spellings = ["Agent Mail", "agent-mail", "AGENT_MAIL_URL", "agentMailInstalled", "x.amPath", "defaultAmPath", "_amPath", #"run("am")"#, "the `am` program",
                         "root/bin/am", "stub am/br", "discovery-init", "file_reservations", "am guard install", "am macros start-session"]
        let innocent = ["I am guarding", "let am = amendments(id)", "const exam = 1", "Amount", "8 am today", "a team mail", #"hour < 12 ? "AM" : "PM""#, "streamPath"]
        let root = try folder(["Sources/a.swift": spellings.joined(separator: "\n"), "Sources/.hidden/b.json": "agent mail\n",
                               "Sources/c.swift": innocent.joined(separator: "\n"), "Sources/d.min.js": "agent mail",
                               "Sources/.build.log": "SwiftCompile AgentMailHooks.swift"])
        let found = try scan(root, ["Sources"])
        XCTAssertEqual(found.lines, ["Sources/.hidden/b.json:1: agent mail"]
            + spellings.enumerated().map { "Sources/a.swift:\($0 + 1): \($1)" })
    }

    func testAFolderThatIsMissingOrEmptyIsAFailure() throws {
        let root = try folder(["Sources/a.swift": "let a = 1\n", "scripts/d.min.js": "//"])
        XCTAssertNoThrow(try scan(root, ["Sources"]))
        XCTAssertThrowsError(try scan(root, ["Sources", "scripts"]), "nothing in it to read")
        XCTAssertThrowsError(try scan(root, ["Sources", "Resources"]), "missing")
    }

    private func folder(_ files: [String: String]) throws -> URL {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("NoAgentMail-\(UUID().uuidString)", isDirectory: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        for (path, text) in files {
            let file = root.appendingPathComponent(path)
            try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try text.write(to: file, atomically: true, encoding: .utf8)
        }
        return root
    }
}
