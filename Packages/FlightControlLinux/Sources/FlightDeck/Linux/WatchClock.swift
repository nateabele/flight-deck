import Foundation

/// The app's `WatchClock` slows down while its window is in the background. A server has none, so this one
/// beats evenly, and only when `run` is called: a command that only asks something starts no timer.
@MainActor
final class WatchClock {
    private struct Subscriber { weak var owner: AnyObject?; let tick: @MainActor () -> Void }
    private var subscribers: [Subscriber] = []

    func add(_ owner: AnyObject, _ tick: @escaping @MainActor () -> Void) { subscribers.append(Subscriber(owner: owner, tick: tick)) }
    func remove(_ owner: AnyObject) { subscribers.removeAll { $0.owner === owner } }

    func beat() {
        subscribers.removeAll { $0.owner == nil }
        for subscriber in subscribers { subscriber.tick() }
    }
}
