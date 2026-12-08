import Foundation

/// What the cutover remembers between launches: `state.json` in its folder. The app writes it, and the
/// dry run reads it.
public struct CutoverRecord: Codable, Equatable, Sendable {
    public var v = 1
    /// The git folder of each repository that is done.
    public var done: [String] = []
    /// Every project that was on at the last launch is done.
    public var finished = false
    /// The agents that have not been told yet; nil before it is known who they are.
    public var untold: [UUID]?
    /// What the user has been shown about each project, so that it is shown once.
    public var shown: [String: [String]] = [:]

    public init() {}

    /// The folder's name in the app's state folder.
    public static let folder = "am-cutover"
    /// The default that switches the cutover off.
    public static let switchKey = "FlightDeckHookCutover"

    public struct Unreadable: LocalizedError { public var errorDescription: String? }

    public static func file(in folder: URL) -> URL { folder.appendingPathComponent("state.json") }

    /// A new one where there is none yet.
    public static func load(from folder: URL) throws -> CutoverRecord {
        let file = file(in: folder)
        guard FileManager.default.fileExists(atPath: file.path) else { return CutoverRecord() }
        guard let record = try? JSONDecoder().decode(CutoverRecord.self, from: Data(contentsOf: file)), record.v == 1 else {
            throw Unreadable(errorDescription: "\(file.path) cannot be read.")
        }
        return record
    }

    // MARK: The brake

    /// How many launches in a row began this work and did not end it.
    public static func attemptsFile(in folder: URL) -> URL { folder.appendingPathComponent("attempts") }

    public static func attempts(in folder: URL) -> Int {
        guard let text = try? String(contentsOf: attemptsFile(in: folder), encoding: .utf8) else { return 0 }
        return Int(text.trimmingCharacters(in: .whitespacesAndNewlines)) ?? 1
    }

    /// Why nothing more is tried. This work may be what ended those launches.
    public static func whyStopped(in folder: URL) -> String? {
        guard attempts(in: folder) >= 2 else { return nil }
        return "Flight Deck stopped twice while it looked after git hooks, so now it leaves them alone. To let it try again, delete \(attemptsFile(in: folder).path)."
    }
}
