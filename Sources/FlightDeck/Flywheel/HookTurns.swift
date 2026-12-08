import Foundation
import IntakeKit

/// Enable, Set Up, Remove and the hook cutover, one at a time in each repository. Its worktrees and
/// folders can be several projects, but they share one set of hooks.
///
/// Turns are app-wide: every `HookTurns` shares them, so whoever holds one excludes everybody else.
@MainActor
final class HookTurns {
    /// Who waits for each repository that somebody is changing, by its common git folder. A repository
    /// is in here only while a turn is held: when the work ends, fails or is cancelled, it goes.
    private static var waiting: [String?: [CheckedContinuation<Void, Never>]] = [:]
    static func isTaken(_ repository: String) -> Bool { waiting[repository] != nil }

    func take<T>(_ hooks: RepoHooks, _ work: @MainActor () async throws -> T) async throws -> T {
        let repository: String?
        do {
            repository = try await offloaded { try hooks.repository()?.path }
        } catch {
            throw FlywheelError.hooksRefused(error.localizedDescription)
        }
        if Self.waiting[repository] == nil {
            Self.waiting[repository] = []
        } else {
            await withCheckedContinuation { Self.waiting[repository]!.append($0) }
        }
        defer {
            if Self.waiting[repository]!.isEmpty { Self.waiting.removeValue(forKey: repository) }
            else { Self.waiting[repository]!.removeFirst().resume() }
        }
        return try await work()
    }
}
