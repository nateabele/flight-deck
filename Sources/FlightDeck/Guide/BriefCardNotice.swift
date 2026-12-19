import Foundation

// Telling the person that a brief card waits for them. The card is a sheet over Flight Deck's window, so
// to someone in another app it came up in silence, and the agent waited for an answer nobody knew it needed.

extension SessionStore {
    /// Follows the queue: a notification for each tab whose card went up, as for a plan that is ready,
    /// and its withdrawal with the card.
    func noteBriefCards() {
        let tabs = repos.flatMap(\.sessions).map(\.id)
        var cards: [UUID: UUID] = [:]
        for (card, requests) in briefConfirms.waiting {
            // A request from an OpenCode server may be any of several tabs'. It is shown on the first:
            // any of them brings the person to the window, and none would leave the card silent.
            for askers in requests { if let tab = tabs.first(where: askers.contains) { cards[tab] = card } }
        }
        let before = briefCards
        guard cards != before else { return }
        briefCards = cards
        let active = appIsActive()
        // Not while the agent's own dialog or plan is open: the tab's one notification is about that, and a
        // card can now close by itself with nobody there. `withdrawNotice` brings the card's up afterwards.
        for tab in tabs where !active && cards[tab] != nil && cards[tab] != before[tab] && !agentWantsYou(tab) { postBriefCard(tab) }
        for tab in before.keys where cards[tab] == nil && !agentWantsYou(tab) { notifier?.withdraw(sessionID: tab) }
    }

    private func agentWantsYou(_ tab: UUID) -> Bool {
        SessionNotificationPolicy.Input(status: statuses[tab], planGate: planGates?.gate(for: tab)).wantsYou
    }

    /// Takes back the notification about the agent's own dialog or plan. A tab has one notification, so
    /// for a card that still waits, the card's takes its place again.
    func withdrawNotice(from tab: UUID) {
        if briefCards[tab] != nil, !appIsActive() { postBriefCard(tab) } else { notifier?.withdraw(sessionID: tab) }
    }

    private func postBriefCard(_ tab: UUID) {
        guard let named = titleAndProject(of: tab) else { return }
        notifier?.notify(sessionID: tab, title: named.title, subtitle: named.project, body: "Your direction is ready to confirm.")
    }

    /// What the sidebar draws for a tab: its agent's status, or that it waits for the person while its card
    /// is up. Not written to `statuses`, which prompts, moves and `GuideGate` act on: the agent itself may
    /// be working or idle. A dialog of the agent's own is shown as that.
    func sidebarStatus(for id: UUID) -> SessionStatus? {
        let status = statuses[id]
        guard briefCards[id] != nil, status?.activity != .waiting || status?.answerless == true else { return status }
        return SessionStatus(activity: .waiting, waitingFor: "confirm the direction", subagentCount: status?.subagentCount ?? 0)
    }
}
