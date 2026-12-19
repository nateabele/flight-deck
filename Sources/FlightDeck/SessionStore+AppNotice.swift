import Foundation

extension SessionStore {
    /// Whether a notice must be kept from the tab's agent now. Frozen: typing at the tab wakes it, and
    /// the display with it, and an inbox's message goes to a stopped process. Or it waits for a person's
    /// answer, which the turn a notice starts would take the place of.
    func isClosedToNotices(_ id: UUID) async -> Bool {
        if sleepController.asleep.contains(id) { return true }
        // Looked at again: reading a transcript takes a moment.
        return await awaitsAnswer(id) || sleepController.asleep.contains(id)
    }

    /// The tab's agent said `BLOCKED:`, and nobody has answered. One that said `WAITING:` waits for no answer.
    func awaitsAnswer(_ id: UUID) async -> Bool {
        guard let swarm = swarmServiceIfBuilt else { return false }
        func isBlocked() -> Bool { swarm.signals[id].map { $0.blocked != nil && !$0.isForWork } ?? false }
        if isBlocked() { return true }
        // After a relaunch the swarm knows of a block only once it was asked, and has read it.
        guard status(for: id)?.activity != .busy, swarm.allRecords.contains(where: { $0.agent(id)?.task != nil }),
              let url = swarm.transcriptURL(id) else { return false }
        let saysSo = await Task.detached(priority: .utility) { SwarmService.lastBlock(in: url)?.isForWork == false }.value
        return saysSo || isBlocked()
    }

    /// Tells a swarm's agent something that can wait until its swarm is not paused. Whether it has it.
    func tellInRunningSwarm(_ id: UUID, _ text: String) async -> Bool {
        let isPaused = (swarmServiceIfBuilt?.allRecords ?? []).contains {
            $0.state == .paused && $0.agent(id)?.task != nil
        }
        guard let appNotice, !isPaused else { return false }
        return await appNotice(id, text)
    }
}
