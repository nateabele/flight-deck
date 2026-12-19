import Foundation

/// What a landing waits for where its stage alone does not say it.
public struct LandingWait: Codable, Equatable, Sendable {
    public enum What: Codable, Equatable, Sendable {
        /// Agents of the branch that still have a task.
        case agents([String])
        /// Tabs of the branch at work with no task. Nothing ends that but the tab.
        case tabs([String])
        /// Every agent that is left has stopped to wait, and none can go on. One sentence for each, worded for a
        /// person (`LandingText.stoppedAgent`).
        case stopped([String])
        /// The landing that has the turn, by its title.
        case turn(String)
        /// The folder for merges and tests is being made.
        case folder
        /// A test run that was ended still has that folder.
        case lastRun
        /// The Integrator's agent still works there. The name of its tab.
        case integrator(String)
        /// Agents use the stack that all branches share.
        case stack(String, [String])
        /// Agents of main have these files.
        case files([Holder])
        /// Something could not be read or done yet, worded to follow "Landing wave 2 · ".
        case retrying(String)
    }
    /// An agent of main, and the landing's files that it has.
    public struct Holder: Codable, Equatable, Sendable {
        public var agent: String
        public var files: [String]
        public init(agent: String, files: [String]) { self.agent = agent; self.files = files }
    }

    public var what: What
    public var since: Date
    /// The person was told that this takes long.
    public var told = false
    public init(_ what: What, since: Date) { self.what = what; self.since = since }

    /// How long a wait may last that nothing else watches.
    public static let long: TimeInterval = 30 * 60

    /// Whether the person should hear of it after `long`. Not for an agent with a task, whose lease has its
    /// own alarm (it exempts a stopped agent, so `.stopped` rings), nor for another landing. The Integrator's tab
    /// rings earlier, and also when nothing waits.
    public var hasAlarm: Bool {
        switch what {
        case .agents, .turn, .files, .integrator: false
        case .tabs, .stopped, .folder, .lastRun, .stack, .retrying: true
        }
    }
    /// Whether `other` is the same wait: who is waited for may change.
    public func isSame(as other: What) -> Bool {
        switch (what, other) {
        case (.agents, .agents), (.tabs, .tabs), (.stopped, .stopped), (.turn, .turn), (.folder, .folder), (.lastRun, .lastRun), (.integrator, .integrator), (.stack, .stack), (.files, .files): true
        case (.retrying(let a), .retrying(let b)): a == b
        default: false
        }
    }
}

/// Every sentence about a landing that a person reads, and what the agents of main and a reopened task are
/// told. None holds an absolute path: the wire, the cards and the tasks' comments show them as they are.
public enum LandingText {
    // MARK: Where it stands

    /// What every screen shows.
    /// `left`: files of the branch's folder that nobody committed, which stay there.
    /// `again`: why the tests run once more.
    public static func line(_ run: LandingRun, waiting: LandingWait.What? = nil, left: [String] = [], again: Disturbed? = nil) -> String {
        stands(run, waiting) + (again.map { ". " + $0.again } ?? "") + (left.isEmpty ? "" : ". Not in this landing: \(names(left)), uncommitted on the branch")
    }

    private static func stands(_ run: LandingRun, _ waiting: LandingWait.What?) -> String {
        let head = name(run)
        if run.stage == .halted { return "Landing stopped: " + (run.reason ?? "nobody knows why") }
        if run.stage == .waitingForMain, let reason = run.reason { return "Landing waits for you: " + reason }
        switch waiting {
        case .agents(let agents)?, .tabs(let agents)?: return "\(head) · waiting for \(list(agents)) to finish"
        case .stopped(let parts)?: return "\(head) · " + stoppedSaid(parts)
        case .turn(let title)?: return "\(head) · after \(title)"
        case .folder?: return "\(head) · preparing a folder for its tests"
        case .lastRun?: return "\(head) · an earlier test run is ending"
        case .integrator(let tab)?: return "\(head) · waiting until the tab \(LockText.shownName(tab)) stops working in the landing folder"
        case .stack(let name, let agents)?: return "\(head) · waiting for \(list(agents)) to free the stack \(name)"
        case .files(let holders)?:
            let files = holders.flatMap(\.files)
            return "Landing waits for \(list(holders.map(\.agent))) to commit \(short(files))"
        case .retrying(let what)?: return "\(head) · \(what)"
        case nil: break
        }
        switch run.stage {
        case .draining: return "\(head) · its agents are finishing"
        case .queued: return "\(head) · waiting for its turn"
        case .merging: return "\(head) · merging with main"
        case .conflict: return "\(head) · the Integrator settles a conflict in \(short(run.conflicts))"
        case .testing: return "\(head) · running tests"
        case .retesting: return "\(head) · running the tests again"
        case .testingMain: return "\(head) · testing main without it"
        case .triage: return "\(head) · the Integrator reads the failed tests"
        case .fixing: return "\(head) · waiting for \(list(run.fixes)) to be fixed"
        case .waitingForMain: return "\(head) · updating main"
        case .landed: return run.wave.map { "Wave \($0) is on main" } ?? "On main"
        case .halted: return head   // above
        }
    }

    /// One agent of a standstill, and what it waits for (task titles): "CopperDuck waits for “Add the page”".
    /// `note`: whose tasks they are, or where they stand, when that is not obvious.
    public static func stoppedAgent(_ agent: String, waitsFor titles: [String], note: String? = nil) -> String {
        guard !titles.isEmpty else { return "\(LockText.shownName(agent)) has stopped and waits for an answer" }
        let tasks = titles.map { "“\(one($0, 60))”" }
        let list = tasks.count < 2 ? tasks.joined() : tasks.dropLast().joined(separator: ", ") + " and " + tasks[tasks.count - 1]
        return "\(LockText.shownName(agent)) waits for \(list)" + (note.map { ", " + one($0, 80) } ?? "")
    }

    /// What a standstill says of the files where main and the branch meet.
    public static func conflictPart(_ files: [String]) -> String { "main and the branch changed \(names(files)) in different ways" }

    /// The log line of a landing that stepped back for agents that wait for each other.
    public static func tookBack(_ run: LandingRun, _ parts: [String]) -> String {
        name(run) + " was taken back so that its branch can claim again: " + parts.joined(separator: "; ")
    }

    /// What the card of a branch with finished work and no landing says when its agents wait for each other.
    public static func standstill(_ parts: [String]) -> String { "Landing · " + stoppedSaid(parts) }

    private static func stoppedSaid(_ parts: [String]) -> String {
        let more = parts.count > 3 ? ["and \(parts.count - 3) more"] : []
        return "every agent left has stopped, and none can go on: " + (Array(parts.prefix(3)) + more).joined(separator: "; ")
    }

    /// "Landing wave 2".
    public static func name(_ run: LandingRun) -> String { run.wave.map { "Landing wave \($0)" } ?? "Landing" }

    /// Why the branch's swarm takes no new task meanwhile (`SwarmHold.reason`).
    public static func hold(_ run: LandingRun) -> String { run.wave.map { "landing wave \($0)" } ?? "landing its work" }

    /// The message of the merge commit.
    public static func message(_ run: LandingRun) -> String {
        "Merge \(run.branch): " + one(run.title, 60) + (run.wave.map { ", wave \($0)" } ?? "")
    }

    /// The notification when a landing stops, waits for the person, or waits too long.
    public static func alert(_ run: LandingRun, waiting: LandingWait.What? = nil) -> (title: String, body: String) {
        let line = line(run, waiting: waiting)
        let title = run.stage == .halted ? "A landing stopped" : run.needsYou ? "A landing waits for you" : "A landing is taking long"
        return (title, one(run.title, 60) + ": " + line)
    }

    // MARK: Reasons

    /// A reason from git, a hook or another part, for a card: one line, with no absolute path. `places`
    /// gives the paths that have a better name than their last part.
    public static func plain(_ text: String, places: [String: String] = [:]) -> String {
        var text = text
        for (path, name) in places.sorted(by: { $0.key.count > $1.key.count }) where path.count > 1 {
            text = text.replacingOccurrences(of: path + "/", with: "").replacingOccurrences(of: path, with: name)
        }
        return one(withoutPaths(text), 300)
    }

    /// Without what a terminal reads as color, title or movement, each replaced by `mark`.
    public static func withoutCodes(_ text: String, mark: String = "") -> String {
        text.replacingOccurrences(of: "\u{1B}(?:\\[[0-?]*[ -/]*[@-~]|\\][^\u{07}\u{1B}\n]*(?:\u{07}|\u{1B}\\\\)?|[ -/]*[0-~])?|\u{9B}[0-?]*[ -/]*[@-~]|[\u{00}-\u{08}\u{0B}\u{0C}\u{0E}-\u{1A}\u{1C}-\u{1F}\u{7F}]",
                                  with: mark, options: .regularExpression)
    }

    /// Every absolute path by its last part alone. Not a web address, nor a path inside the project. A path can
    /// follow a colon, a "=" or a compiler's flag.
    static func withoutPaths(_ text: String) -> String {
        text.replacingOccurrences(of: "file://(?=/)", with: "", options: .regularExpression)
            .replacingOccurrences(of: "(?:(?<![\\p{L}\\p{N}_.~/-])|(?<=(?:^|\\s)-(?:isystem|iquote|idirafter|[A-Za-z])))/(?!/)(?:[^\\s/'\"`<>():,;]+/)+([^\\s/'\"`<>():,;]*)", with: "$1",
                                  options: .regularExpression)
    }

    public static let notSetUp = "the project's settings for separate branches are gone, or have no test command: restore the settings file in the project's .flightdeck folder, or set the project up again in Settings"
    public static let needsApproval = "the setup, the test command, the failure pattern or the branch that Landing updates changed and wait for your approval"
    public static func invalidSettings(_ why: String) -> String { "the settings for separate branches cannot be used: " + plain(why) }
    public static let stopped = "its agents were stopped"
    public static func elsewhere(_ head: String?, branch: String) -> String {
        "its folder is on \(head.map(LockText.shown) ?? "no branch"), not on \(LockText.shown(branch))"
    }
    public static func branchIsGone(_ branch: String) -> String { "the branch \(LockText.shown(branch)) is gone" }
    public static let cutOff = "the tests were cut off twice"
    public static let timedOut = "the tests took longer than 3 hours"
    /// `why` is the runner's own: the login shell ended first, or the folder could not be opened.
    /// The folder of a test run was removed while the tests ran, so git cannot say what they ran on.
    public static let folderGone = "the landing folder was removed while the tests ran, so they say nothing about this branch. Retry makes it again"
    public static func nothingRan(_ why: String) -> String { "the tests did not run" + (why.isEmpty ? "" : ": " + plain(why)) }
    /// Why a test run says nothing about the merge. `files`: what is not as it was when the run began.
    public enum Disturbed: Codable, Equatable, Sendable {
        case tab(String, files: [String]), appWasClosed(files: [String]), otherCommit

        /// While the tests run again.
        public var again: String {
            switch self {
            case .tab(let tab, _): "The tests run again: \(LockText.shownName(tab)) was at work in the landing folder meanwhile"
            case .appWasClosed(let files): "The tests run again: Flight Deck was closed for a part of them, and " + (files.isEmpty ? "another commit was checked out there" : "\(names(files)) changed")
            case .otherCommit: "The tests run again: another commit was checked out in the landing folder meanwhile"
            }
        }
        /// After the second time.
        public var twice: String {
            switch self {
            case .tab(let tab, let files):
                "\(LockText.shownName(tab)) was at work in the landing folder during both runs of the tests, and "
                    + (files.isEmpty ? "another commit was checked out there" : "\(names(files)) changed there") + ". Nobody knows what they ran on"
            case .appWasClosed, .otherCommit: "another commit was checked out in the landing folder during both runs of the tests, so they say nothing about this branch"
            }
        }
    }
    /// How many files of each kind are named. The next look names the others.
    private static let mostNamed = 10

    /// What is not in main's checkout as main has it, after git or the app stopped in the middle of an update:
    /// for each kind of file what to do, and the command last, so that it can be copied. Nobody is told to commit
    /// any: that would put untested code on main. Not cut to one line's length, or a command would be wrong.
    public static func halfway(_ left: LandingLeft, branch: String) -> String {
        func some(_ files: [String]) -> (names: String, more: String) {
            let shown = files.prefix(mostNamed).map(LockText.shown), more = files.count - shown.count
            let names = shown.count < 2 ? shown.joined() : shown.dropLast().joined(separator: ", ") + " and " + shown[shown.count - 1]
            return (names, more == 0 ? "" : ", then \(more) more")
        }
        var parts = [left.files.isEmpty ? "git stopped halfway in the main checkout, and nothing lands while it holds the lock"
                     : "git stopped halfway in the main checkout, and nothing lands until these files are there as main has them"]
        // Before the command, which fails while it is there.
        if let lock = left.lock {
            let name = lock.hasSuffix("/.git/index.lock") ? ".git/index.lock" : LockText.shown((lock as NSString).lastPathComponent)
            parts.append("git left \(name) behind, and no git command works in the main checkout until it is removed. Flight Deck does not remove it: when no git runs there, remove it yourself")
        }
        if !left.copies.isEmpty {
            let (names, more) = some(left.copies)
            parts.append("Move \(left.copies.count == 1 ? "this one" : "these") to the Trash, \(left.copies.count == 1 ? "a copy" : "copies") of what is on \(LockText.shown(branch)): \(names)\(more)")
        }
        if !left.staged.isEmpty {
            let files = left.staged.prefix(mostNamed), more = left.staged.count - files.count
            parts.append("Take \(left.staged.count == 1 ? "this one" : "these") out of the index, where git put \(left.staged.count == 1 ? "it" : "them")\(more == 0 ? "" : ", then \(more) more"): git restore --staged -- "
                + files.map(LockText.argument).joined(separator: " "))
        }
        if !left.edited.isEmpty {
            let (names, more) = some(left.edited)
            parts.append("Look at \(names)\(more) first: \(left.edited.count == 1 ? "it is" : "they are") neither main's nor the branch's, so \(left.edited.count == 1 ? "it" : "they") can hold somebody's work")
        }
        if !left.mains.isEmpty {
            let files = left.mains.prefix(mostNamed), more = left.mains.count - files.count
            parts.append("Put \(left.mains.count == 1 ? "this one" : "these") back as main has \(left.mains.count == 1 ? "it" : "them")\(more == 0 ? "" : ", then \(more) more"): git restore --source=HEAD --staged --worktree -- "
                + files.map(LockText.argument).joined(separator: " "))
        }
        return parts.joined(separator: ". ")
    }
    /// Git cannot say which files an update that stopped halfway left. Nothing lands until it can.
    public static func halfwayUnread(_ words: String) -> String {
        "git stopped halfway in the main checkout, and it cannot say which files it left, so nothing lands. Git says: " + plain(words)
    }
    /// After an app swap, the git of the app before may still be at it.
    public static let gitStillWrites = "git still writes the files of a landing in the main checkout"

    public static func archived(_ intake: String, _ tasks: [String]) -> String {
        "\(one(intake, 60)) is archived, so nobody can fix \(list(tasks)). Restore it, then retry"
    }
    public static func inTrash(_ intake: String, _ tasks: [String]) -> String {
        "the intake \(one(intake, 60)) is in the Trash, so nobody can fix \(list(tasks)). Put it back, then retry"
    }
    /// Changes in the main checkout that belong to no agent, so only the person can say what they are.
    public static func unheld(_ files: [String]) -> String {
        "\(names(files)) \(files.count == 1 ? "has" : "have") changes in the main checkout that no agent holds. Commit them or move them away"
    }
    /// A file that git will not write over, though no status shows it as changed.
    public static func inTheWay(_ files: [String], words: String) -> String {
        files.isEmpty ? "the main checkout cannot take it now. Git says: " + plain(words)
            : "\(names(files)) \(files.count == 1 ? "is" : "are") in the way in the main checkout. Commit or move \(files.count == 1 ? "it" : "them")"
    }
    public static func wrongBranch(_ other: String?, main: String) -> String {
        "the main checkout is on \(other.map(LockText.shown) ?? "no branch"), not on \(LockText.shown(main))"
    }
    /// The 30 minutes are the landing's. Who has the files can have changed in that time.
    public static func late(_ holders: [LandingWait.Holder]) -> String {
        "it has waited 30 minutes for \(short(holders.flatMap(\.files))), which \(list(holders.map(\.agent))) \(holders.count == 1 ? "has" : "have") open"
    }

    /// The files that git names in "would be overwritten by merge", each on a line of its own after a tab.
    public static func files(inWords words: String) -> [String] {
        words.split(whereSeparator: \.isNewline).filter { $0.hasPrefix("\t") }.map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
    }

    // MARK: Finished work that no landing has taken up

    public static let waitsForResume = "Landing waits until you resume this intake"
    public static func waitsForYou(_ banner: String) -> String { "Landing waits for you: " + plain(banner) }
    public static let waitsForRetry = "Landing waits for you: its agents were stopped. Retry lands what they finished"
    public static let gitIsSilent = "Landing · git does not answer in the main checkout"
    public static let gitIsSilentThere = "git does not answer in the main checkout"
    public static let tasksUnknown = "Landing · the tasks of this intake cannot be read"
    public static let notBegun = "Landing has not begun yet"
    public static func stands(stopped why: String) -> String { "Landing stopped: " + why }
    public static func gone(_ branch: String) -> String {
        "Landing waits for you: the branch \(LockText.shown(branch)) is gone, so nothing of it lands until it is there again"
    }
    /// A wave is closed, and the branch has nothing new for it.
    public static func uncommitted(_ files: [String]) -> String {
        "Landing has nothing new from this branch, and nobody committed \(names(files)) in its folder"
    }
    public static func notKnownYet(_ tasks: [String]) -> String { "Landing · it is not known yet where the work of \(list(tasks)) is" }
    /// Closed tasks whose closing commit is neither on the branch nor on main.
    public static func notThere(_ tasks: [String], branch: String) -> String {
        "Landing waits for you: \(list(tasks)) \(tasks.count == 1 ? "was" : "were") closed with work that is not on \(LockText.shown(branch)). Bring it there, or press Retry if nothing is missing"
    }

    // MARK: What a branch does that is not landing

    public static let preparing = "Making its branch"
    public static let working = "Working. Each finished wave lands by itself"
    public static func paused(_ banner: String?) -> String { banner.map { "Paused: " + plain($0) } ?? "Paused" }
    public static let kept = "Stopped. Its work stays on its branch"
    public static func kept(because why: String) -> String { "Finished. Its branch is kept: " + plain(why) }

    // MARK: Answers to the person

    public static let notReady = "Flight Deck is still starting. Try again in a minute."
    public static let off = "Flight Control is off in this project."
    public static let noBranch = "This intake has no branch of its own."
    public static let noBranches = "No intake has a branch of its own."
    public static let allOnMain = "Everything on this branch is on main."
    public static let openTasks = "This intake still has open tasks. Run it again: what it finishes lands by itself."
    public static let unread = "Flight Deck could not read the branch. Try again in a minute."
    public static func busy(_ line: String, needsYou: Bool) -> String {
        needsYou ? "\(line). It goes on by itself after that." : "It is under way. \(line)."
    }
    public static let noTasksYet = "Flight Deck does not know the tasks of this intake yet. Try again in a minute."
    public static let noSuchIntake = "That does not name an intake."
    public static let noLog = "No tests have run for this branch yet."

    // MARK: Answers to the Integrator

    public static let notYours = "Only the Integrator of this project can answer that, or you in a terminal of your own."
    public static let questionIsOver = "Flight Deck asks nothing about a landing now. Stop here."
    public static func otherQuestion(_ open: String) -> String {
        "That answer names another question. The open one is \(open). Answer it only if you were asked about it in this tab."
    }
    public static func wrongAnswer(_ stage: LandingStage) -> String {
        stage == .conflict ? "The open question is a conflict. Settle the files, then run: flightdeck landing resolved"
            : "The open question is about failed tests. Answer with blame, file or not-ours."
    }
    public static func unresolved(_ files: [String]) -> String { "These files are not settled yet: " + names(files) + "." }
    public static func notMerged(_ why: String) -> String { "The merge could not be finished: " + plain(why) }
    public static let merged = "The merge is done, and Flight Deck tests it now. You are finished."
    public static func notTheBranchs(_ tasks: [String]) -> String {
        "\(list(tasks)) \(tasks.count == 1 ? "is not a task" : "are not tasks") of this branch. Name one of its tasks, or use file."
    }
    public static func notReopened(_ tasks: [String]) -> String { "\(list(tasks)) could not be reopened. Run the command again." }
    /// `failed`: named too, and still closed.
    public static func reopened(_ tasks: [String], failed: [String] = []) -> String {
        "\(list(tasks)) went back to an agent. "
            + (failed.isEmpty ? "" : "\(list(failed)) could not be reopened, so the landing does not wait for \(failed.count == 1 ? "it" : "them"). ") + "You are finished."
    }
    public static let notFiled = "The task could not be made. Run the command again."
    public static func filed(_ task: String) -> String { "\(task) is open on the branch. You are finished." }
    public static let goesOn = "The branch lands as it is. You are finished."

    // MARK: To an agent of main

    /// Why main, which has the code that a stopped agent waits for, did not come into its branch.
    public enum MainStays: Equatable, Sendable {
        /// The agent has changes of its own in files that main changed too.
        case changedHere([String])
        /// Another agent has files open that main changed.
        case held([String])
        /// Main's changes and the branch's meet in these files.
        case conflicts([String])
        /// The agent that waits holds a lock on files that main changed itself.
        case heldByYou([String])
        /// As `conflicts`, while the landing drains: it waits for this agent, so it cannot settle the files.
        case conflictsHoldingLanding([String])
    }

    /// Typed at the stopped agent, once for each cause.
    public static func mainDidNotCome(_ why: MainStays) -> String {
        let start = "Flight Deck: main has the code you wait for, and it did not come into your branch: "
        switch why {
        case .changedHere(let files):
            return start + "\(names(files)) \(files.count == 1 ? "has" : "have") changes in your branch's folder that are not committed, and main changed \(files.count == 1 ? "it" : "them") too. "
                + "Commit them as soon as they are whole (git commit -m '…' -- <your files>), and main comes in at the next quiet moment."
        case .held(let files):
            return start + "another agent has \(names(files)) open, and main changed \(files.count == 1 ? "it" : "them"). Main comes in when that agent is done."
        case .heldByYou(let files):
            return start + "you still hold the lock on \(names(files)), and main changed \(files.count == 1 ? "it" : "them"). Main comes in when you no longer hold \(files.count == 1 ? "it" : "them")."
        case .conflictsHoldingLanding(let files):
            return start + "main and your branch changed \(names(files)) in different ways, and the landing of your branch waits for you to end your work. Merge main into your branch yourself, settle those files, commit, and go on."
        case .conflicts(let files):
            return start + "main and your branch changed \(names(files)) in different ways. The landing of your branch settles that, so go on with what you can do without it."
        }
    }

    /// Asks the holder of files that a landing waits for to commit them. Never a way around: the landing
    /// waits for as long as it takes.
    public static func askToCommit(branch: String, files: [String]) -> String {
        """
        Flight Deck: the branch \(LockText.shown(branch)) is finished and waits to land on main. It changes files that you have open:
        \(files.prefix(20).map { "- " + LockText.shown($0) }.joined(separator: "\n"))\(files.count > 20 ? "\n- and \(files.count - 20) more" : "")
        Commit your work in them as soon as it is whole, naming only your files: git commit -m '…' -- <your files>
        If you locked one by hand and are done with it, release it: flightdeck lock release ':/<file>'
        Do not hurry a change that is half done. The branch waits for you.
        """
    }

    // MARK: In a task

    /// `text` without this Mac's folders: a project may publish its tasks. `places` are cut out, longest
    /// first, the home folder becomes "~", and any other absolute path its last part.
    public static func withoutPlaces(_ text: String, places: [String], home: String = NSHomeDirectory()) -> String {
        var text = text
        for place in places.sorted(by: { $0.count > $1.count }) where place.count > 1 {
            text = text.replacingOccurrences(of: place + "/", with: "").replacingOccurrences(of: place, with: ".")
        }
        return withoutPaths(home.count > 1 ? text.replacingOccurrences(of: home, with: "~") : text)
    }

    /// The comment on a task that goes back to an agent, and the body of one that is made for a failure.
    /// `tail`: the last lines of the log, with no place of this Mac in them.
    public static func failure(reason: String, tail: String, intake: UUID) -> String {
        "Flight Deck merged this branch with main, and the tests of the merge failed.\n\n"
            + reason.trimmingCharacters(in: .whitespacesAndNewlines) + log(tail, intake)
    }

    /// The title and the body of the task, or of the need, for a main that fails its own tests.
    public static func redMain(commit: String, failures: [String], tail: String, intake: UUID) -> (title: String, body: String) {
        let named = failures.isEmpty ? "The log does not name them."
            : failures.prefix(40).map { "- " + one($0, 200) }.joined(separator: "\n") + (failures.count > 40 ? "\n- and \(failures.count - 40) more" : "")
        return ("Main fails its own tests",
                "Flight Deck ran the project's tests on main at \(commit.prefix(12)), without any branch, and these failed:\n\(named)\n\nNo branch caused it. Branches go on landing while they add no failure of their own." + log(tail, intake))
    }

    /// Why nobody repairs main. `intake` is the one that works on main, if any does.
    public static func redMainUnfiled(_ failures: [String], intake: String?, hasNeed: Bool) -> String {
        let what = failures.isEmpty ? "see the log" : list(failures)
        guard let intake else { return "No intake works on main, so nobody repairs it: \(what)." + (hasNeed ? "" : " The task for it could not be made.") }
        return "The task for it could not be made in \(one(intake, 60)), so nobody repairs it: \(what)."
    }

    /// The Integrator's question is over, and its agent goes on.
    public static func integratorGoesOn(_ tab: String) -> (title: String, body: String) {
        ("The Integrator is still at work", "Its question is over, but the tab \(LockText.shownName(tab)) still works in the landing folder after 10 minutes. No branch lands until it stops.")
    }

    private static func log(_ tail: String, _ intake: UUID) -> String {
        let shown = tail.split(separator: "\n", omittingEmptySubsequences: false).map { String($0.prefix(400)) }.joined(separator: "\n")
        return (shown.isEmpty ? "" : "\n\nThe end of the log:\n```\n\(shown.replacingOccurrences(of: "```", with: "'''"))\n```")
            + "\n\nThe whole log is on the Mac that ran the tests: flightdeck landing log \(intake.uuidString.lowercased())"
    }

    // MARK: Lists

    /// "A", "A and B", "A, B and 2 more".
    public static func list(_ names: [String]) -> String {
        let names = names.reduce(into: [String]()) { if !$0.contains($1) { $0.append($1) } }.map(LockText.shownName)
        switch names.count {
        case 0: return "nobody"
        case 1: return names[0]
        case 2: return "\(names[0]) and \(names[1])"
        case 3: return "\(names[0]), \(names[1]) and \(names[2])"
        default: return "\(names[0]), \(names[1]) and \(names.count - 2) more"
        }
    }

    /// Files by their whole path from the top of the checkout: here a person has to find them.
    private static func names(_ files: [String]) -> String { list(files) }

    /// "Router.swift", "Router.swift and 2 more files".
    private static func short(_ files: [String]) -> String {
        guard let first = files.first else { return "its files" }
        let name = LockText.shownName((first as NSString).lastPathComponent)
        return files.count == 1 ? name : "\(name) and \(files.count - 1) more file\(files.count == 2 ? "" : "s")"
    }

    /// One line of at most `most` characters.
    private static func one(_ text: String, _ most: Int) -> String {
        let line = LockText.shown(text.split(whereSeparator: \.isNewline).map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }.joined(separator: " "))
        return line.count <= most ? line : line.prefix(most - 1) + "…"
    }
}

/// The files of an update of main's checkout that are not there as main has them.
public struct LandingLeft: Codable, Equatable, Sendable {
    /// Main has no such file, and it is what the branch has.
    public var copies: [String] = []
    /// Main has it, and git removed or changed it.
    public var mains: [String] = []
    /// Neither main's nor the branch's.
    public var edited: [String] = []
    /// New files that git put in the index. A commit would take them, whatever is on disk.
    public var staged: [String] = []
    /// The file `index.lock` that a dead git left behind, while no git works there. Never removed by Flight Deck.
    public var lock: String?
    public init(copies: [String] = [], mains: [String] = [], edited: [String] = [], staged: [String] = [], lock: String? = nil) {
        self.copies = copies; self.mains = mains; self.edited = edited; self.staged = staged; self.lock = lock
    }
    public var isEmpty: Bool { copies.isEmpty && mains.isEmpty && edited.isEmpty && staged.isEmpty }
    /// Every file named, once.
    public var files: [String] { Array(Set(copies + mains + edited + staged)).sorted() }

    private enum CodingKeys: String, CodingKey { case copies, mains, edited, staged, lock }
    // A list saved by a build from before `staged` has none.
    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.init(copies: try c.decodeIfPresent([String].self, forKey: .copies) ?? [], mains: try c.decodeIfPresent([String].self, forKey: .mains) ?? [],
                  edited: try c.decodeIfPresent([String].self, forKey: .edited) ?? [], staged: try c.decodeIfPresent([String].self, forKey: .staged) ?? [],
                  lock: try c.decodeIfPresent(String.self, forKey: .lock))
    }
}
