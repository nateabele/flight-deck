import Foundation
import IntakeKit

/// A project's settings for parallel intakes while a person sets them up.
///
/// Approving is a security step: the commands come from a file that anybody who can change the repository can
/// change. So what is approved is the value that was on the screen, it is saved as it was shown, and a file
/// that changed meanwhile is shown again.
@MainActor
final class LaneSetupModel: ObservableObject {
    struct Inputs {
        var load: () -> LaneSettingsLoad
        var save: (LaneSettings) throws -> Void
        /// The digest of the commands that the person approved last, in their own preferences.
        var approved: () -> String?
        var approve: (String) -> Void
        /// `copy` is what the settings copy now.
        var scan: (_ copy: [String]) async -> LaneScan
        /// The local branches; nil when git cannot say.
        var branches: () async -> Set<String>? = { nil }
        /// The branch that git calls main, for a file that names none; nil when git cannot say.
        var defaultMain: () async -> String? = { nil }
        var lastLog: () -> URL? = { nil }
        /// The commands that the person approved for the intakes with a branch only; nil once they approved them for
        /// all. With no other approval the person stopped using branches.
        var finishing: () -> String? = { nil }
        /// Changes that approval, and no other.
        var approveFinishing: (String) -> Void = { _ in }
        /// An intake has a branch, or is getting one.
        var keepsBranch: () -> Bool = { false }
        var stop: () -> Void = {}
        var folderExists: () -> Bool = { true }
        /// The project's agents use worktrees of their own, and the person did not set up branches all the same.
        /// As far as it is known; `look` finds out.
        var hasOwnWorktrees: () -> Bool = { false }
        var look: () async -> Void = {}
    }

    enum State: Equatable { case notSetUp, needsApproval(isChanged: Bool), ready, stopped, invalid(String)
        /// Stopped, and the commands that the intakes with a branch run have changed since.
        case finishingNeedsApproval
        /// New intakes share main, whatever the file says.
        case ownWorktrees
    }

    enum Step: Equatable {
        case closed
        /// The project is being looked at for a proposal.
        case looking
        case editing
        /// Exactly this is saved and approved.
        case reviewing(LaneSettings)
    }

    /// What the button under the fields does.
    enum Finish: Equatable { case review, save }

    struct File: Identifiable, Equatable {
        var path: String
        var bytes: Int64?
        /// Nothing in the checkout matches it.
        var isMissing = false
        var id: String { path }
    }

    @Published private(set) var state = State.notSetUp
    @Published private(set) var step = Step.closed
    /// The person approved commands before the agents had worktrees of their own.
    @Published private(set) var hasOlderApproval = false
    @Published var draft = LaneSettings() {
        didSet { if draft.failurePattern != oldValue.failurePattern { trial = nil } }
    }
    /// Nothing was saved for the project before.
    @Published private(set) var isProposal = false
    /// What can be copied: first what was chosen when the section was opened, then the rest. Every entry of the
    /// draft's `copy` is in one of them: what is copied and not shown could be a file nobody wants copied.
    @Published private(set) var chosenFiles: [File] = []
    @Published private(set) var otherFiles: [File] = []
    @Published private(set) var isScanning = false
    /// What the failure pattern found in the last log.
    @Published private(set) var trial: String?
    @Published private(set) var isTrying = false
    /// Why the last button did nothing.
    @Published private(set) var note: String?

    private let inputs: Inputs
    private var loaded = LaneSettingsLoad.missing
    private var scan: LaneScan?
    @Published private var branches: Set<String>?
    /// Which branch Landing updates while the file names none (`Inputs.defaultMain`).
    @Published private(set) var defaultMain: String?
    /// The branches are being read, which the settings' main branch is checked against.
    @Published private(set) var isChecking = false
    private var work: Task<Void, Never>?
    private var reading: Task<Void, Never>?

    init(_ inputs: Inputs) {
        self.inputs = inputs
        refresh()
    }

    /// Reads the file again. Not under a person who edits: `finish` compares. Commands that are shown for
    /// approval and are not in the file any more are taken away.
    func refresh() {
        if case .reviewing = step, inputs.load() != loaded { return giveUp() }
        guard step == .closed else { return }
        loaded = inputs.load()
        let approved = inputs.approved(), finishing = inputs.finishing(), hasOwnWorktrees = inputs.hasOwnWorktrees()
        state = switch LaneReadiness.of(loaded, approved: approved) {
        case .notSetUp: hasOwnWorktrees ? .ownWorktrees : .notSetUp
        case .needsApproval(let settings):
            // With no branch left nobody runs them, whatever they say.
            if approved == nil, finishing != nil {
                finishing == settings.commandDigest || !inputs.keepsBranch() ? .stopped : .finishingNeedsApproval
            } else if hasOwnWorktrees {
                finishing == settings.commandDigest || !inputs.keepsBranch() ? .ownWorktrees : .finishingNeedsApproval
            } else {
                .needsApproval(isChanged: approved != nil)
            }
        case .ready: hasOwnWorktrees ? .ownWorktrees : .ready
        case .invalid(let why): .invalid(why)
        }
        hasOlderApproval = approved != nil && (state == .ownWorktrees || state == .finishingNeedsApproval)
    }

    /// Finds out whether the project's agents use worktrees of their own.
    func look() async {
        await inputs.look()
        // The window changed its state. It looks again, and this one need not have an answer.
        guard !Task.isCancelled else { return }
        refresh()
    }

    // MARK: Steps

    func open() {
        refresh()
        guard step == .closed else { return }
        note = nil
        guard inputs.folderExists() else { note = "The project's folder is gone"; return }
        if case .invalid = state {} else { readBranches() }
        switch state {
        case .invalid: break
        case .needsApproval, .stopped, .finishingNeedsApproval: if case .loaded(let settings) = loaded { step = .reviewing(Self.cleaned(settings)) }
        case .ready: if case .loaded(let settings) = loaded { edit(settings) }
        case .notSetUp, .ownWorktrees:
            // Set up before its agents had worktrees, or by somebody else.
            if case .needsApproval(let settings) = LaneReadiness.of(loaded, approved: nil) { step = .reviewing(Self.cleaned(settings)); return }
            isProposal = true
            step = .looking
            var copy: [String] = []
            if case .loaded(let settings) = loaded { copy = settings.copy }
            look(for: copy) { [weak self] scan in
                guard let self, step == .looking else { return }
                // A file with no test command yet keeps the rest of what it says.
                var proposal = scan.proposal
                if case .loaded(let settings) = loaded { proposal = settings; proposal.gate = scan.proposal.gate }
                edit(proposal)
            }
        }
    }

    func close() {
        step = .closed
        isProposal = false
        work?.cancel()
        work = nil
        reading?.cancel()
        reading = nil
        isScanning = false
        isChecking = false
        // All of it is as old as the last look: the file, the folders and the branches change meanwhile.
        scan = nil
        branches = nil
        chosenFiles = []
        otherFiles = []
        trial = nil
        note = nil
        refresh()
    }

    /// From the exact commands back to the fields.
    func edit() {
        guard case .reviewing(let shown) = step else { return }
        note = nil
        edit(shown)
    }

    private func edit(_ settings: LaneSettings) {
        draft = settings
        step = .editing
        listFiles()
        if scan == nil { look(for: settings.copy) { [weak self] _ in self?.listFiles() } }
    }

    /// Either shows the commands for approval, or saves at once when they are as they were approved.
    func finish() {
        guard step == .editing, problem == nil, !isChecking else { return }
        note = nil
        let settings = Self.cleaned(draft)
        switch finishes {
        case .review: step = .reviewing(settings)
        case .save: if write(settings) { close() }
        }
    }

    /// Whether what is shown for approval can be approved.
    var canApprove: Bool {
        guard case .reviewing = step else { return false }
        return !isChecking && problem == nil
    }

    /// What the review says of the files.
    static func copies(_ settings: LaneSettings) -> String {
        guard !settings.copy.isEmpty else { return "Copies no files" }
        return "Copies \(settings.copy.count) file\(settings.copy.count == 1 ? "" : "s"): " + settings.copy.joined(separator: ", ")
    }

    /// No new intake gets a branch. One that has a branch, or is getting one, keeps the approval until its work
    /// has landed: a branch that is still to be made, or whose making failed, is made after this too.
    func stopUsing() {
        guard state == .ready else { return }
        inputs.stop()
        close()
    }

    /// Takes back an approval that no new intake uses while the agents have worktrees of their own. It would serve
    /// them again the day the agents stop. The intakes that have a branch keep it, as after `stopUsing`.
    func withdraw() {
        guard step == .closed, hasOlderApproval else { return }
        inputs.stop()
        close()
    }

    func approve() {
        guard canApprove, case .reviewing(let shown) = step, write(shown) else { return }
        // Approved for what the header says: there, the intakes that have a branch, and nobody else.
        if state == .finishingNeedsApproval { inputs.approveFinishing(shown.commandDigest) } else { inputs.approve(shown.commandDigest) }
        close()
    }

    /// Whether the file now says `settings`.
    private func write(_ settings: LaneSettings) -> Bool {
        let now = inputs.load()
        guard now == loaded else { giveUp(); return false }
        guard now != .loaded(settings) else { return true }
        do { try inputs.save(settings) } catch {
            note = "Could not save: \((error as? LaneSettingsUnwritable)?.why ?? error.localizedDescription)"
            return false
        }
        return true
    }

    /// Somebody changed the file. Closed, and not shown anew at once: the button that approves would be under
    /// the person's finger while the commands above it change.
    private func giveUp() {
        close()
        note = "The settings changed while they were open, and nothing was saved."
    }

    // MARK: The draft

    /// As it runs: the space around a command is not part of it, and the approval must not say otherwise.
    static func cleaned(_ settings: LaneSettings) -> LaneSettings {
        func trimmed(_ text: String?) -> String? {
            let text = text?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            return text.isEmpty ? nil : text
        }
        var settings = settings
        settings.setup = trimmed(settings.setup)
        settings.gate = trimmed(settings.gate) ?? ""
        settings.main = trimmed(settings.main)
        settings.stackName = settings.stack == .shared ? trimmed(settings.stackName) : nil
        // A space can belong to a pattern.
        if settings.failurePattern?.isEmpty == true { settings.failurePattern = nil }
        return settings
    }

    var finishes: Finish { Self.cleaned(draft).commandDigest == inputs.approved() ? .save : .review }

    /// False for a draft that says what the file says, with its commands approved.
    var hasChanges: Bool { finishes == .review || loaded != .loaded(Self.cleaned(draft)) }

    /// Why the settings on the screen cannot be used.
    var problem: String? {
        if case .reviewing(let shown) = step { return problem(of: shown) }
        return problem(of: Self.cleaned(draft))
    }

    private func problem(of settings: LaneSettings) -> String? {
        // A shell passes a comment, and every landing would pass its tests.
        guard settings.gate.components(separatedBy: "\n").contains(where: {
            let line = $0.trimmingCharacters(in: .whitespacesAndNewlines)
            return !line.isEmpty && !line.hasPrefix("#")
        }) else { return "Enter the command that runs the project's tests" }
        if let pattern = settings.failurePattern, let problem = LanePatternTrial.problem(pattern) { return problem }
        if let name = settings.stackName, !LaneSettings.validStackName(name) {
            return "A stack name has only a to z, 0 to 9 and -, and at most 32 of them"
        }
        if let main = settings.main {
            guard LaneSettings.validBranch(main) else { return "“\(main)” is not a branch name" }
            if let branches, !branches.contains(main) { return "There is no branch \(main) in this project" }
        }
        return settings.copy.lazy.compactMap(LaneSettings.copyProblem).first
    }

    // MARK: Files

    func copies(_ file: File) -> Bool { draft.copy.contains(file.path) }

    func setCopies(_ file: File, _ isCopied: Bool) {
        draft.copy.removeAll { $0 == file.path }
        if isCopied { draft.copy = (draft.copy + [file.path]).sorted() }
    }

    /// The size of what is copied, as far as it is known.
    var copiedBytes: Int64 { (chosenFiles + otherFiles).filter(copies).compactMap(\.bytes).reduce(0, +) }

    private func listFiles() {
        let ignored = Dictionary((scan?.ignored ?? []).map { ($0.path, $0.bytes) }) { first, _ in first }
        // Those that are listed stay where they are while a person ticks them.
        let listed = chosenFiles.map(\.path)
        let chosen = listed + draft.copy.filter { !listed.contains($0) && !(ignored[$0] != nil && otherFiles.map(\.path).contains($0)) }
        chosenFiles = chosen.map { path in
            let bytes = ignored[path] ?? scan?.others[path]
            return File(path: path, bytes: bytes, isMissing: scan != nil && bytes == nil)
        }
        otherFiles = ignored.keys.filter { !chosen.contains($0) }.sorted().map { File(path: $0, bytes: ignored[$0]) }
    }

    private func readBranches() {
        isChecking = true
        reading = Task { [weak self, inputs] in
            let branches = await inputs.branches()
            let defaultMain = await inputs.defaultMain()
            guard !Task.isCancelled, let self else { return }
            self.branches = branches
            self.defaultMain = defaultMain
            isChecking = false
        }
    }

    /// `copy`: what the settings that are opened copy. Not the draft's, which can be that of the last time.
    private func look(for copy: [String], _ then: @escaping (LaneScan) -> Void) {
        isScanning = true
        work = Task { [weak self, inputs] in
            let scan = await inputs.scan(copy)
            guard !Task.isCancelled, let self else { return }
            self.scan = scan
            isScanning = false
            then(scan)
        }
    }

    // MARK: The failure pattern

    /// What is wrong with the pattern itself is said beside the button that saves (`problem`).
    var canTryPattern: Bool {
        guard let pattern = draft.failurePattern, !pattern.isEmpty else { return false }
        return !isTrying && LanePatternTrial.problem(pattern) == nil
    }
    var hasLog: Bool { inputs.lastLog() != nil }

    func tryPattern() {
        guard canTryPattern, let pattern = draft.failurePattern, let log = inputs.lastLog() else { return }
        isTrying = true
        Task {
            // Up to 10 seconds of work (`GateResult.readingTime`).
            let text = await Task.detached(priority: .userInitiated) { LanePatternTrial.read(log, pattern: pattern) }.value
            isTrying = false
            if draft.failurePattern == pattern { trial = text }
        }
    }
}

/// A failure pattern tried on a real log, with the code that a landing reads it with.
enum LanePatternTrial {
    /// Names listed; the rest are counted.
    private static let shown = 3

    static func problem(_ pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return "The failure pattern is not a valid regular expression" }
        return regex.numberOfCaptureGroups > 0 ? nil : "The failure pattern needs parentheses around the part that names a test"
    }

    static func read(_ log: URL, pattern: String) -> String {
        guard let data = try? Data(contentsOf: log) else { return "The last log could not be read" }
        return describe(GateResult.read(exitCode: 1, log: String(decoding: data, as: UTF8.self), pattern: pattern))
    }

    static func describe(_ result: GateResult) -> String {
        let names = result.failures.sorted(), more = result.cut ? ". The log was not read to its end" : ""
        guard !names.isEmpty else { return "It names no failure in the last log" + more }
        let rest = names.count > shown ? " and \(names.count - shown) more" : ""
        return "It names \(names.count) failure\(names.count == 1 ? "" : "s") in the last log: \(names.prefix(shown).joined(separator: ", "))\(rest)" + more
    }
}

extension LaneSetupModel.Inputs {
    @MainActor
    static func live(project: String, preferences: PreferencesStore, lastLog: @escaping () -> URL?,
                     keepsBranch: @escaping () -> Bool = { false }, ownWorktrees: OwnWorktreesWatch? = nil) -> Self {
        let url = URL(fileURLWithPath: project, isDirectory: true), store = LaneSettingsStore()
        return Self(load: { store.load(project: url) }, save: { try store.save($0, project: url) },
                    approved: { preferences.projectSettings(project).laneCommandsApproved },
                    approve: { digest in
                        var settings = preferences.projectSettings(project)
                        settings.laneCommandsApproved = digest
                        settings.laneCommandsFinishing = nil
                        // Also when git has not answered yet: nothing on the screen said that new intakes share main.
                        if let ownWorktrees, ownWorktrees.isDetected(project) != false { settings.lanesBesideWorktrees = true }
                        preferences.setProjectSettings(project, settings)
                    },
                    scan: { await LaneScan.run(project: project, copy: $0) },
                    branches: { await LandingGit().branches(in: project).map { Set($0.tips.keys) } },
                    defaultMain: {
                        guard let branches = await LandingGit().branches(in: project), case .branch(let main) = LandingGit.mainBranch(named: nil, among: branches) else { return nil }
                        return main
                    },
                    lastLog: lastLog,
                    finishing: { preferences.projectSettings(project).laneCommandsFinishing },
                    approveFinishing: { digest in
                        var settings = preferences.projectSettings(project)
                        settings.laneCommandsFinishing = digest
                        preferences.setProjectSettings(project, settings)
                    },
                    keepsBranch: keepsBranch,
                    stop: {
                        var settings = preferences.projectSettings(project)
                        // One for the branches that exist stays, unless the file says again what was approved for all.
                        if case .ready = LaneReadiness.of(store.load(project: url), approved: settings.laneCommandsApproved) {
                            settings.laneCommandsFinishing = nil
                        }
                        settings.laneCommandsFinishing = settings.laneCommandsFinishing ?? settings.laneCommandsApproved
                        settings.laneCommandsApproved = nil
                        settings.lanesBesideWorktrees = nil
                        preferences.setProjectSettings(project, settings)
                    },
                    folderExists: {
                        var isFolder: ObjCBool = false
                        return FileManager.default.fileExists(atPath: project, isDirectory: &isFolder) && isFolder.boolValue
                    },
                    hasOwnWorktrees: { ownWorktrees?.holdsBack(project, preferences.projectSettings(project)) == true },
                    look: { await ownWorktrees?.look(project) })
    }
}
