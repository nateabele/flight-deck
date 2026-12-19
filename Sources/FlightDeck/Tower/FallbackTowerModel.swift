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

    private enum Outcome { case answered(Result<Data, Error>), timer }

    /// One model against the clock. The loser is cancelled, which is what stops a slow `claude`
    /// child process. Throws `.timedOut` if the clock wins.
    private func limited(_ model: TowerModel, system: String, user: String, schema: String) async throws -> Data {
        let clock = self.clock, wait = switchAfter
        let first: Outcome = await withTaskGroup(of: Outcome?.self) { group in
            group.addTask {
                do { return .answered(.success(try await model.complete(system: system, user: user, schema: schema))) }
                catch { return .answered(.failure(error)) }
            }
            group.addTask {
                do { try await clock.sleep(for: wait); return .timer } catch { return nil }
            }
            var outcome: Outcome = .timer
            for await result in group {
                guard let result else { continue }
                outcome = result
                group.cancelAll()
                break
            }
            return outcome
        }
        switch first {
        case .answered(let result): return try result.get()
        case .timer: throw TowerModelError.timedOut
        }
    }

    func complete(system: String, user: String, schema: String) async throws -> Data {
        guard let secondary else {
            // No second model is no reason to wait forever: a `claude` stuck on a login prompt
            // would hold the tower "busy" until the app quit. The same limit, and the same
            // "can't reach a model" when it passes; the first model's own errors pass through.
            do { return try await limited(primary, system: system, user: user, schema: schema) } catch {
                if !Task.isCancelled, error as? TowerModelError == .timedOut { throw TowerModelError.unavailable }
                throw error
            }
        }

        do { return try await limited(primary, system: system, user: user, schema: schema) } catch {
            if Task.isCancelled { throw error }
        }
        // The second gets the same limit: if both hang, the person still gets an answer, and "I
        // can't reach a model" beats a request that never returns.
        do {
            let data = try await limited(secondary, system: system, user: user, schema: schema)
            lock.withLock { _switched = true }
            return data
        } catch {
            if Task.isCancelled { throw error }
            throw TowerModelError.unavailable
        }
    }
}
