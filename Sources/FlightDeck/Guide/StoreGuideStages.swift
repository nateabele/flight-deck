import FleetKit
import Foundation
import GuideKit

// Which tabs have a stage, and what the store does for them.

extension SessionStore {
    func hasGuideStage(_ session: Session) -> Bool {
        GuideLaunch.hasStage(mode: preferences?.guideMode ?? .developer,
                             guided: preferences?.isGuided(project: session.workingDirectory) ?? false, worker: session.isSwarmWorker)
    }

    /// Gives every tab that should have a stage one, and takes it from the rest. On every beat, because a
    /// mode or a project can be switched under an open tab. Two looks and nothing else for a coder.
    func syncGuideStages() {
        guard guideStages.seams != nil, preferences?.guideMode != .developer || !guideStages.byTab.isEmpty else { return }
        guideStages.sync(Set(repos.flatMap(\.sessions).filter(hasGuideStage).map(\.id)))
    }

    func refreshGuideStages() {
        syncGuideStages()
        guideStages.refresh()
    }

    /// Whether a conversation that is just being made starts its project: there is a person to ask and no
    /// brief yet. Asked only where a new conversation is launched, never for a resumed or restored one.
    func opensNewProject(_ session: Session) -> Bool {
        guard hasGuideStage(session) else { return false }
        let project = GuideProject.locate(from: URL(fileURLWithPath: session.transcriptDirectory, isDirectory: true),
                                          ceiling: URL(fileURLWithPath: session.workingDirectory, isDirectory: true))
        return project.map(Brief.state) ?? .absent == .absent
    }

    /// What a tab that starts a project is called until its plan has a name.
    static let newProjectTitle = "New project"

    /// The plan's name becomes the tab's, unless somebody else has named it. Only here and on the phone:
    /// `rename` would type `/rename` into the terminal, over what the person is writing.
    func planIsNamed(_ name: String, in id: UUID) {
        guard let session = session(for: id), session.ownTitle == session.title, let name = session.agent.sanitizedTitle(name) else { return }
        setOwnTitle(name, of: id)
    }

    /// Whether claude asks in `id` about trusting a folder that Flight Deck made in this run and that is
    /// still empty. Any other folder may hold what somebody else put there.
    func asksToTrustNewFolder(_ id: UUID) -> Bool {
        guard let asked = trustScreen(for: id)?.folder else { return false }
        let folder = URL(fileURLWithPath: asked, isDirectory: true).resolvingSymlinksInPath()
        guard madeFolders.contains(folder.path), let inside = try? FileManager.default.contentsOfDirectory(atPath: folder.path) else { return false }
        return inside.allSatisfy { $0 == ".DS_Store" }
    }

    /// Whether `project`'s brief is on a stage the person can see, beside one of `askers`' terminals.
    func isOnStage(_ project: URL, askers: Set<UUID>) -> Bool {
        askers.contains { tab in
            guard guideStages.visible(for: tab) != nil, let shown = guideStages.seams?.projectRoot(of: tab) else { return false }
            return shown.resolvingSymlinksInPath().path == project.resolvingSymlinksInPath().path
        }
    }

    /// `guide.stage` from `caller`. Only the caller's own stage, whose tab its token names: a plain shell
    /// has none, and nothing in the request could name another.
    func changeGuideStage(_ text: String, caller: ControlCaller, cid: Int) -> ServerFrame {
        let change: StageChange
        do { change = try StageRules.read(text) } catch {
            return .err(cid: cid, code: "stage_refused", message: (error as? StageRefusal)?.message)
        }
        guard case .session(let tab) = caller, guideStages.apply(change, to: tab) else {
            return .err(cid: cid, code: "no_stage", message: "No stage is open beside this tab, or the file is not one of its product.")
        }
        return .ack(cid: cid)
    }
}
