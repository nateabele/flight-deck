import XCTest

/// `scripts/agent-vm-pins.sh` (review H-4), run against a stand-in `gh` and `curl`: it takes each
/// pin from its own publishing step of a successful master run, never from a line some other step
/// printed, and only once GHCR holds it. Writes a copy of the pins file, never the real one.
final class AgentVMPinsScriptTests: XCTestCase {
    private var root: URL!
    private let real = "sha256:" + String(repeating: "a", count: 64)
    private let forged = "sha256:" + String(repeating: "f", count: 64)
    private let kernel = String(repeating: "b", count: 64)

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory.appendingPathComponent("fd-pins-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root.appendingPathComponent("bin"), withIntermediateDirectories: true)
        try Data("""
            public enum AgentVMPins {
                public static let imageDigest = "PLACEHOLDER"
                public static let kernelSHA256 = "PLACEHOLDER"
            }

            """.utf8).write(to: root.appendingPathComponent("pins.swift"))
    }

    override func tearDown() { try? FileManager.default.removeItem(at: root) }

    private var script: String {
        URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().appendingPathComponent("scripts/agent-vm-pins.sh").path
    }

    /// A `gh` that answers for one run: its metadata, its jobs, and each job's log, in which the
    /// kernel job also has an earlier step that prints a forged image pin.
    private func stubs(meta: String, ghcrHas: [String]) throws {
        let log = """
            image\tPrint the digest\t2026-11-05T01:00:00.0000000Z FD_PIN image \(real)
            kernel\tSet up job\t2026-11-05T01:01:00.0000000Z FD_PIN image \(forged)
            kernel\tPush the kernel, its source and its configuration\t2026-11-05T01:02:00.0000000Z FD_PIN kernel \(kernel)
            kernel\tPost run\t2026-11-05T01:03:00.0000000Z FD_PIN image \(forged)
            """
        try Data(log.utf8).write(to: root.appendingPathComponent("run.log"))
        let gh = """
            #!/bin/bash
            args="$*"
            case "$args" in
              *"--json workflowName"*) echo "\(meta)" ;;
              *"--json jobs"*) case "$args" in *'"image"'*) echo 101 ;; *'"kernel"'*) echo 202 ;; esac ;;
              *"--log --job 101"*) grep '^image' "\(root.path)/run.log" ;;
              *"--log --job 202"*) grep '^kernel' "\(root.path)/run.log" ;;
              *"--log"*) cat "\(root.path)/run.log" ;;
            esac
            """
        let curl = """
            #!/bin/bash
            case "$*" in
              *token*) echo '{"token":"anon"}' ;;
              *) for d in \(ghcrHas.joined(separator: " ")); do case "$*" in *"$d"*) printf 200; exit 0 ;; esac; done; printf 404 ;;
            esac
            """
        for (name, text) in [("gh", gh), ("curl", curl)] {
            let path = root.appendingPathComponent("bin/" + name).path
            try Data(text.utf8).write(to: URL(fileURLWithPath: path))
            chmod(path, 0o755)
        }
    }

    private func run(_ arguments: [String]) throws -> (Int32, String) {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/bin/bash")
        p.arguments = [script] + arguments
        p.environment = ["PATH": root.appendingPathComponent("bin").path + ":/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin",
                         "FD_PINS_FILE": root.appendingPathComponent("pins.swift").path]
        p.standardInput = FileHandle.nullDevice
        let out = Pipe()
        p.standardOutput = out
        p.standardError = out
        try p.run()
        let data = out.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        return (p.terminationStatus, String(decoding: data, as: UTF8.self))
    }

    private var pins: String { (try? String(contentsOf: root.appendingPathComponent("pins.swift"), encoding: .utf8)) ?? "" }

    func testAPinIsReadFromItsOwnStepNeverFromALinePrintedElsewhere() throws {
        try stubs(meta: "Agent VM image and kernel master push success", ghcrHas: [real, kernel])
        let (status, output) = try run(["4242"])
        XCTAssertEqual(status, 0, output)
        XCTAssertTrue(pins.contains("imageDigest = \"\(real)\""), pins)
        XCTAssertTrue(pins.contains("kernelSHA256 = \"\(kernel)\""), pins)
        XCTAssertFalse(pins.contains(forged), "the forged line from another step was taken")
    }

    func testARunThatIsNotASuccessfulMasterRunOfThisWorkflowIsRefused() throws {
        for meta in ["Agent VM image and kernel some-branch push success", "Agent VM image and kernel master pull_request success",
                     "Agent VM image and kernel master push failure", "Another workflow master push success"] {
            try stubs(meta: meta, ghcrHas: [real, kernel])
            let (status, output) = try run(["4242"])
            XCTAssertNotEqual(status, 0, "\(meta): \(output)")
            XCTAssertTrue(pins.contains("imageDigest = \"PLACEHOLDER\""), meta)
        }
    }

    func testADigestGHCRDoesNotHoldIsRefused() throws {
        try stubs(meta: "Agent VM image and kernel master push success", ghcrHas: [kernel])
        let (status, output) = try run(["4242"])
        XCTAssertNotEqual(status, 0, output)
        XCTAssertTrue(output.contains("is not on ghcr.io"), output)
        XCTAssertTrue(pins.contains("imageDigest = \"PLACEHOLDER\""))
    }
}
