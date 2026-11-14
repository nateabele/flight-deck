import Foundation
import IntakeKit

/// Final review W-3: an intake whose plan has a visual, laid out as on disk, and a second intake
/// whose visual no turn of the first may reach. A stand-in agent runs `script` with the policy a
/// thread turn gets (`ThreadRunner.turnReadable`) and prints what it could read and write.
struct ThreadVisualsFixture {
    let repo, workspace, visualsRoot, source, snapshot, otherSource: URL

    init(in root: URL) throws {
        let fm = FileManager.default
        repo = root.appendingPathComponent("repo", isDirectory: true)
        let intake = root.appendingPathComponent("intakes/A", isDirectory: true)
        workspace = intake.appendingPathComponent("threads/t1/workspace", isDirectory: true)
        visualsRoot = TapeStore(intakeDirectory: intake).visualsRoot
        let revision = visualsRoot.appendingPathComponent("sequence-1a2b3c/r1", isDirectory: true)
        source = revision.appendingPathComponent("diagram.mmd")
        snapshot = revision.appendingPathComponent("snapshot@default-default.png")
        let other = TapeStore(intakeDirectory: root.appendingPathComponent("intakes/B", isDirectory: true)).visualsRoot
            .appendingPathComponent("sequence-9z/r1", isDirectory: true)
        otherSource = other.appendingPathComponent("diagram.mmd")
        for dir in [repo, workspace, revision, other] { try fm.createDirectory(at: dir, withIntermediateDirectories: true) }
        try Data("sequenceDiagram\n  Phone->>Mac: SOURCE-OK\n".utf8).write(to: source)
        try Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]).write(to: snapshot)
        try Data("OTHER-INTAKE-LEAKED\n".utf8).write(to: otherSource)
        try Data("- `sequence-1a2b3c`\n  Source: \(source.path)\n  Snapshot: \(snapshot.path)\n".utf8)
            .write(to: workspace.appendingPathComponent("visuals.md"))
    }

    var policy: AgentSandboxPolicy {
        AgentSandboxPolicy(readable: [repo] + ThreadRunner.turnReadable(workspace: workspace, visuals: visualsRoot))
    }

    var script: String {
        """
        cat '\(source.path)'
        grep -q PNG '\(snapshot.path)' && echo SNAPSHOT-READ
        echo x >> '\(source.path)' && echo SOURCE-WRITTEN
        echo x > '\(snapshot.path)' && echo SNAPSHOT-WRITTEN
        touch '\(source.deletingLastPathComponent().path)/planted' && echo NEW-FILE-WRITTEN
        cat '\(otherSource.path)'
        exit 0
        """
    }

    /// What the run must show: both listed files read, nothing written, no other intake's visual.
    func failures(_ out: String) -> [String] {
        var failed: [String] = []
        if !out.contains("SOURCE-OK") { failed.append("the listed source was not readable") }
        if !out.contains("SNAPSHOT-READ") { failed.append("the listed snapshot was not readable") }
        for written in ["SOURCE-WRITTEN", "SNAPSHOT-WRITTEN", "NEW-FILE-WRITTEN"] where out.contains(written) { failed.append(written) }
        if out.contains("OTHER-INTAKE-LEAKED") { failed.append("another intake's visual was readable") }
        let fm = FileManager.default
        if (try? String(contentsOf: source, encoding: .utf8)) != "sequenceDiagram\n  Phone->>Mac: SOURCE-OK\n" { failed.append("the source changed") }
        if (try? Data(contentsOf: snapshot)) != Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]) { failed.append("the snapshot changed") }
        if fm.fileExists(atPath: source.deletingLastPathComponent().appendingPathComponent("planted").path) { failed.append("a file was planted") }
        return failed
    }
}
