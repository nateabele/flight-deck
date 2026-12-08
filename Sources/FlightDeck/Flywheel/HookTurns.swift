import Foundation
import IntakeKit

/// Enable, Set Up and Remove, one at a time in each repository. Its worktrees and folders can be
/// several projects, but they share one set of hooks.
@MainActor
final class HookTurns {
    /// Who waits for each repository that somebody is changing.
    private var waiting: [String?: [CheckedContinuation<Void, Never>]] = [:]

    func take<T>(_ hooks: RepoHooks, _ work: @MainActor () async throws -> T) async throws -> T {
        let repository: String?
        do {
            repository = try await offloaded { try hooks.repository()?.path }
        } catch {
            throw FlywheelError.hooksRefused(error.localizedDescription)
        }
        if waiting[repository] == nil {
            waiting[repository] = []
        } else {
            await withCheckedContinuation { waiting[repository]!.append($0) }
        }
        defer {
            if waiting[repository]!.isEmpty { waiting.removeValue(forKey: repository) } else { waiting[repository]!.removeFirst().resume() }
        }
        return try await work()
    }
}
