import Foundation

/// Tries the main model, and hands the turn to the second one when the first errors or has not
/// answered after `switchAfter`. The spoken request must not hang on a slow model: the person is
/// waiting with nothing on screen.
final class FallbackTowerModel: TowerModel, @unchecked Sendable {
    private let primary: TowerModel
    private let secondary: TowerModel?
    private let switchAfter: Duration
    private let clock: any Clock<Duration>
    private let lock = NSLock()
    private var _switched = false

    /// True once the second model answered, so the service can say so once.
    var switched: Bool { lock.withLock { _switched } }

    init(primary: TowerModel, secondary: TowerModel?, switchAfter: Duration = .seconds(6), clock: any Clock<Duration>) {
        self.primary = primary; self.secondary = secondary; self.switchAfter = switchAfter; self.clock = clock
    }

    private enum Outcome { case primary(Result<Data, Error>), timer }

    func complete(system: String, user: String, schema: String) async throws -> Data {
        // With no second model there is nothing to switch to: wait for the first, however long.
        guard let secondary else { return try await primary.complete(system: system, user: user, schema: schema) }

        let primary = self.primary, clock = self.clock, wait = switchAfter
        let first: Outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask {
                do { return .primary(.success(try await primary.complete(system: system, user: user, schema: schema))) }
                catch { return .primary(.failure(error)) }
            }
            group.addTask {
                do { try await clock.sleep(for: wait); return .timer } catch { return nil }
            }
            var outcome: Outcome = .timer
            for await result in group {
                guard let result else { continue }
                outcome = result
                // The loser is cancelled: that is what stops a slow `claude` child process.
                group.cancelAll()
                break
            }
            return outcome
        }
        if case .primary(.success(let data)) = first { return data }

        do {
            let data = try await secondary.complete(system: system, user: user, schema: schema)
            lock.withLock { _switched = true }
            return data
        } catch {
            if Task.isCancelled { throw error }
            throw TowerModelError.unavailable
        }
    }
}
