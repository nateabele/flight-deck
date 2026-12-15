import Foundation

/// What a landing waits for where its stage alone does not say it.
public struct LandingWait: Codable, Equatable, Sendable {
    public enum What: Codable, Equatable, Sendable {
        /// Agents of the branch that still have a task.
        case agents([String])
        /// Tabs of the branch at work with no task. Nothing ends that but the tab.
        case tabs([String])
        /// The landing that has the turn, by its title.
        case turn(String)
        /// The folder for merges and tests is being made.
        case folder
        /// A test run that was ended still has that folder.
        case lastRun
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
    /// own alarm, nor for another landing.
    public var hasAlarm: Bool {
        switch what {
        case .agents, .turn, .files: false
        case .tabs, .folder, .lastRun, .stack, .retrying: true
        }
    }
    /// Whether `other` is the same wait: who is waited for may change.
    public func isSame(as other: What) -> Bool {
        switch (what, other) {
        case (.agents, .agents), (.tabs, .tabs), (.turn, .turn), (.folder, .folder), (.lastRun, .lastRun), (.stack, .stack), (.files, .files): true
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
    public static func line(_ run: LandingRun, waiting: LandingWait.What? = nil) -> String {
        let head = name(run)
        if run.stage == .halted { return "Landing stopped: " + (run.reason ?? "nobody knows why") }
        if run.stage == .waitingForMain, let reason = run.reason { return "Landing waits for you: " + reason }
        switch waiting {
        case .agents(let agents)?, .tabs(let agents)?: return "\(head) · waiting for \(list(agents)) to finish"
        case .turn(let title)?: return "\(head) · after \(title)"
        case .folder?: return "\(head) · preparing a folder for its tests"
        case .lastRun?: return "\(head) · an earlier test run is ending"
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
        text = text.replacingOccurrences(of: "(?<![\\p{L}\\p{N}_.~:/-])/(?:[^\\s/'\"():,]+/)+([^\\s/'\"():,]*)", with: "$1", options: .regularExpression)
        return one(text, 300)
    }

    public static let notSetUp = "separate branches are no longer set up for this project"
    public static let needsApproval = "the setup and test commands changed and wait for your approval"
    public static func invalidSettings(_ why: String) -> String { "the settings for separate branches cannot be used: " + plain(why) }
    public static let stopped = "its agents were stopped"
    public static func elsewhere(_ head: String?, branch: String) -> String {
        "its folder is on \(head.map(LockText.shown) ?? "no branch"), not on \(LockText.shown(branch))"
    }
    public static let cutOff = "the tests were cut off twice"
    public static let timedOut = "the tests took longer than 3 hours"
    public static func partly(_ files: [String]) -> String {
        "git stopped halfway. The main checkout has a part of this branch in \(names(files)), and it is not committed"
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
    public static func late(_ holders: [LandingWait.Holder]) -> String {
        "\(list(holders.map(\.agent))) \(holders.count == 1 ? "has" : "have") had \(short(holders.flatMap(\.files))) open for 30 minutes"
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
    public static func busy(_ line: String) -> String { "It is under way. \(line)." }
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
    public static func reopened(_ tasks: [String]) -> String { "\(list(tasks)) went back to an agent. You are finished." }
    public static let notFiled = "The task could not be made. Run the command again."
    public static func filed(_ task: String) -> String { "\(task) is open on the branch. You are finished." }
    public static let goesOn = "The branch lands as it is. You are finished."

    // MARK: To an agent of main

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
    /// first, and the home folder becomes "~".
    public static func withoutPlaces(_ text: String, places: [String], home: String = NSHomeDirectory()) -> String {
        var text = text
        for place in places.sorted(by: { $0.count > $1.count }) where place.count > 1 {
            text = text.replacingOccurrences(of: place + "/", with: "").replacingOccurrences(of: place, with: ".")
        }
        return home.count > 1 ? text.replacingOccurrences(of: home, with: "~") : text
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
