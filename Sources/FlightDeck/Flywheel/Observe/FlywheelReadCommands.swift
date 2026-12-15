import Foundation
import IntakeKit

/// Read-only `br` wrappers for Observe, with injected runner and path. A read that fails or
/// returns an unexpected shape yields `nil` (the lane degrades to "unavailable") rather
/// than throwing — a substrate hiccup must never take down the drawer.
///
/// Every argv here is taken verbatim from Task 1's live probe,
/// `docs/superpowers/notes/2026-09-24-observe-command-shapes.md` — the source of truth
/// for the exact flags/flag order each lane needs.
struct FlywheelReadCommands {
    let runner: FlywheelProcessRunner
    let brPath: String

    init(runner: FlywheelProcessRunner = SystemFlywheelProcessRunner(), brPath: String = "br") {
        self.runner = runner
        self.brPath = brPath
    }

    init(tools: FlywheelToolPaths) { self.init(brPath: tools.br) }

    struct RawAgent: Decodable, Equatable { let name: String }
    struct RawBead: Decodable, Equatable {
        let id: String; let title: String; let status: String; let assignee: String?
    }
    struct RawReservation: Decodable, Equatable {
        let file: String; let holder: String; let since: Date; let waiters: [String]
    }
    struct RawDepEdge: Decodable, Equatable { let from: String; let to: String }
    struct RawEvent: Decodable, Equatable { let agent: String; let kind: String; let at: Date }

    /// `br` needs `--db <path>` scoping every read to this project's beads database —
    /// positioned *after* the subcommand and its flags (not as a leading global flag),
    /// which keeps `argv.prefix(2)` (and so the fake-runner response key in tests) stable
    /// and independent of the project path. Confirmed live: findings doc, "Beads lanes".
    private func beadsDBPath(project: String) -> String {
        URL(fileURLWithPath: project).appendingPathComponent(".beads/beads.db").path
    }

    /// One decode helper so every lane degrades identically. Returns nil on non-zero exit
    /// or unparseable stdout; logs once at that point (caller decides log cadence).
    private func read<T>(_ exe: String, _ argv: [String], project: String,
                          decode: (Data) -> T?) async -> T? {
        guard let (stdout, code) = try? await runner.run(exe, argv, cwd: project), code == 0,
              let data = stdout.data(using: .utf8) else { return nil }
        return decode(data)
    }

    private static let decoder: JSONDecoder = {
        let d = JSONDecoder(); d.dateDecodingStrategy = .iso8601; return d
    }()

    /// `br list --status in_progress --json --db <project>/.beads/beads.db` — CONFIRMED.
    /// Envelope is `{issues:[...], total, limit, offset, has_more}`; only `issues` matters
    /// here. Item shape is `IssueWithCounts`, which does carry `assignee` (optional).
    func inProgressBeads(project: String) async -> [RawBead]? {
        struct Envelope: Decodable { let issues: [RawBead] }
        let argv = ["list", "--status", "in_progress", "--json", "--db", beadsDBPath(project: project)]
        return await read(brPath, argv, project: project) {
            (try? Self.decoder.decode(Envelope.self, from: $0))?.issues
        }
    }

    /// `br graph --all --json --db <db>` — the same command release reads live
    /// (`IntakeKit/GraphReader`), decoded by the same `GraphSnapshot.decodeEdges`. `from` is the
    /// dependent, `to` its dependency. Sorted so a repoll with the same graph is equal.
    func depEdges(project: String) async -> [RawDepEdge]? {
        await read(brPath, ["graph", "--all", "--json", "--db", beadsDBPath(project: project)], project: project) { data in
            (try? GraphSnapshot.decodeEdges(graph: data)).map { edges in
                edges.map { RawDepEdge(from: $0.dependent, to: $0.dependency) }
                    .sorted { ($0.from, $0.to) < ($1.from, $1.to) }
            }
        }
    }
}
