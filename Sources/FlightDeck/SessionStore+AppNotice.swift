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

    /// The tab's agent said `BLOCKED:`, and nobody has answered.
    func awaitsAnswer(_ id: UUID) async -> Bool {
        guard let swarm = swarmServiceIfBuilt else { return false }
        if swarm.signals[id]?.blocked != nil { return true }
        // After a relaunch the swarm knows of a block only once it was asked, and has read it.
        guard status(for: id)?.activity != .busy, swarm.allRecords.contains(where: { $0.agent(id)?.task != nil }),
              let url = swarm.transcriptURL(id) else { return false }
        let isBlocked = await Task.detached(priority: .utility) { SwarmService.lastBlock(in: url) != nil }.value
        return isBlocked || swarm.signals[id]?.blocked != nil
    }

    /// Tells a swarm's agent something that can wait until its swarm is not paused. Whether it has it.
    /// The pause every launch begins with, which the first pass ends, is not one to wait for.
    func tellInRunningSwarm(_ id: UUID, _ text: String) async -> Bool {
        let isPaused = (swarmServiceIfBuilt?.allRecords ?? []).contains {
            $0.state == .paused && $0.banner != SwarmStore.restartBanner && $0.agent(id)?.task != nil
        }
        guard let appNotice, !isPaused else { return false }
        return await appNotice(id, text)
    }
}
