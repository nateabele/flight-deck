import AppKit
import IntakeKit

/// What a person asked of an intake's card, and what came of it. The swarm service holds it, so that an answer
/// is still there when the card is drawn anew.
@MainActor
final class LaneDesk: ObservableObject {
    /// Files as a person sees them, or a test.
    struct Files {
        var exists: (URL) -> Bool = { FileManager.default.fileExists(atPath: $0.path) }
        var open: (URL) -> Void = { NSWorkspace.shared.open($0) }
        var reveal: (URL) -> Void = { NSWorkspace.shared.activateFileViewerSelecting([$0]) }
    }

    @Published private(set) var retrying: Set<UUID> = []
    @Published private var answers: [UUID: [LaneCard.Action: String]] = [:]
    var files = Files()

    /// Why the last press of `action` did nothing.
    func answer(_ action: LaneCard.Action, swarm: UUID) -> String? { answers[swarm]?[action] }

    func perform(_ action: LaneCard.Action, record: SwarmRecord, service: SwarmService) {
        switch action {
        case .setUp: set(service.openLaneSettings(record.project), action, record.id)
        case .showLog: show(service.landings?.log(record.id), orSay: "The log is gone", action, record.id, files.open)
        case .showFolder:
            show(URL(fileURLWithPath: record.checkout, isDirectory: true), orSay: "The folder is gone", action, record.id, files.reveal)
        case .retry, .land:
            guard !retrying.contains(record.id), let landings = service.landings else { return }
            retrying.insert(record.id)
            set(nil, action, record.id)
            Task {
                set(await landings.retry(record.id), action, record.id)
                retrying.remove(record.id)
            }
        }
    }

    /// The landings moved: `needsPerson` says of which the person is still asked something.
    ///
    /// An answer to Retry stays until then, whatever else moves: a landing that stands still is reported again
    /// and again.
    func landingsMoved(needsPerson: (UUID) -> Bool) {
        for (swarm, said) in answers where !needsPerson(swarm) {
            let rest = said.filter { $0.key != .retry && $0.key != .land }
            if rest.count != said.count { answers[swarm] = rest }
        }
    }

    private func set(_ answer: String?, _ action: LaneCard.Action, _ swarm: UUID) {
        if answers[swarm]?[action] != answer { answers[swarm, default: [:]][action] = answer }
    }

    private func show(_ url: URL?, orSay gone: String, _ action: LaneCard.Action, _ swarm: UUID, _ open: (URL) -> Void) {
        guard let url, files.exists(url) else { return set(gone, action, swarm) }
        set(nil, action, swarm)
        open(url)
    }
}
