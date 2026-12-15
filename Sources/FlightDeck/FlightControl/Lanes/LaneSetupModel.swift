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
        var scan: () async -> LaneScan
        var lastLog: () -> URL? = { nil }
    }

    enum State: Equatable { case notSetUp, needsApproval(isChanged: Bool), ready, invalid(String) }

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
        var id: String { path }
    }

    @Published private(set) var state = State.notSetUp
    @Published private(set) var step = Step.closed
    @Published var draft = LaneSettings() {
        didSet { if draft.failurePattern != oldValue.failurePattern { trial = nil } }
    }
    /// Nothing was saved for the project before.
    @Published private(set) var isProposal = false
    /// What can be copied: first what was chosen when the fields were opened, then the rest.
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
    private var work: Task<Void, Never>?

    init(_ inputs: Inputs) {
        self.inputs = inputs
        refresh()
    }

    /// Reads the file again. Not under a person who edits: `finish` compares.
    func refresh() {
        guard step == .closed else { return }
        loaded = inputs.load()
        let approved = inputs.approved()
        state = switch LaneReadiness.of(loaded, approved: approved) {
        case .notSetUp: .notSetUp
        case .needsApproval: .needsApproval(isChanged: approved != nil)
        case .ready: .ready
        case .invalid(let why): .invalid(why)
        }
    }

    // MARK: Steps

    func open() {
        refresh()
        guard step == .closed else { return }
        note = nil
        switch state {
        case .invalid: break
        case .needsApproval: if case .loaded(let settings) = loaded { step = .reviewing(Self.cleaned(settings)) }
        case .ready: if case .loaded(let settings) = loaded { edit(settings) }
        case .notSetUp:
            isProposal = true
            step = .looking
            look { [weak self] scan in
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
        isScanning = false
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
        if scan == nil { look { [weak self] _ in self?.listFiles() } }
    }

    /// Either shows the commands for approval, or saves at once when they are as they were approved.
    func finish() {
        guard step == .editing, problem == nil else { return }
        note = nil
        let settings = Self.cleaned(draft)
        switch finishes {
        case .review: step = .reviewing(settings)
        case .save: if write(settings) { close() }
        }
    }

    func approve() {
        guard case .reviewing(let shown) = step, write(shown) else { return }
        inputs.approve(shown.commandDigest)
        close()
    }

    /// Whether the file now says `settings`.
    private func write(_ settings: LaneSettings) -> Bool {
        let now = inputs.load()
        guard now == loaded else {
            close()
            open()
            note = "The settings changed while they were open. This is what they say now."
            return false
        }
        guard now != .loaded(settings) else { return true }
        do { try inputs.save(settings) } catch {
            note = "Could not save: \((error as? LaneSettingsUnwritable)?.why ?? error.localizedDescription)"
            return false
        }
        return true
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

    /// Why the draft cannot be used yet.
    var problem: String? {
        let settings = Self.cleaned(draft)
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
            if let branches = scan?.branches, !branches.contains(main) { return "There is no branch \(main) in this project" }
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
        let sizes = Dictionary((scan?.ignored ?? []).map { ($0.path, $0.bytes) }) { first, _ in first }
        // Those that are listed stay where they are while a person ticks them.
        let chosen = chosenFiles.isEmpty ? draft.copy : chosenFiles.map(\.path)
        chosenFiles = chosen.map { File(path: $0, bytes: sizes[$0]) }
        otherFiles = sizes.keys.filter { !chosen.contains($0) }.sorted().map { File(path: $0, bytes: sizes[$0]) }
    }

    private func look(_ then: @escaping (LaneScan) -> Void) {
        isScanning = true
        work = Task { [weak self, inputs] in
            let scan = await inputs.scan()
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
    static func live(project: String, preferences: PreferencesStore, lastLog: @escaping () -> URL?) -> Self {
        let url = URL(fileURLWithPath: project, isDirectory: true), store = LaneSettingsStore()
        return Self(load: { store.load(project: url) }, save: { try store.save($0, project: url) },
                    approved: { preferences.projectSettings(project).laneCommandsApproved },
                    approve: { digest in
                        var settings = preferences.projectSettings(project)
                        settings.laneCommandsApproved = digest
                        preferences.setProjectSettings(project, settings)
                    },
                    scan: { await LaneScan.run(project: project) }, lastLog: lastLog)
    }
}
