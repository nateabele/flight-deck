import Foundation

/// How one run of the project's test command ended.
public struct GateResult: Codable, Equatable, Sendable {
    /// Bytes of one log line that the pattern sees.
    static let longestLine = 4096
    /// Names kept from one log.
    static let mostFailures = 500
    /// Processor seconds for one log. 50 MB of ordinary lines take 1 to 5, by the kind of core.
    static let readingTime = 10.0

    public var exitCode: Int32
    /// What the pattern named. Empty when nothing could be named.
    public var failures: Set<String>
    /// The pattern the log was read with. Names from two patterns cannot be compared.
    public var pattern: String?
    /// Whether something may be missing from `failures`. What it names did fail, but a name that is
    /// not in it proves nothing.
    public var cut: Bool

    public init(exitCode: Int32, failures: Set<String> = [], pattern: String? = nil, cut: Bool = false) {
        self.exitCode = exitCode
        self.failures = failures
        self.pattern = pattern
        self.cut = cut
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exitCode = try c.decode(Int32.self, forKey: .exitCode)
        failures = try c.decodeIfPresent(Set<String>.self, forKey: .failures) ?? []
        pattern = try c.decodeIfPresent(String.self, forKey: .pattern)
        cut = try c.decodeIfPresent(Bool.self, forKey: .cut) ?? false
    }

    /// Group 1 of each log line that matches `pattern` names one failure. A pattern that is invalid
    /// or has no group 1 names none; an empty one is no pattern. It can take `readingTime`, so not on
    /// the main actor.
    public static func read(exitCode: Int32, log: String, pattern: String?) -> GateResult {
        read(exitCode: exitCode, log: log, pattern: pattern, within: readingTime)
    }

    static func read(exitCode: Int32, log: String, pattern: String?, within seconds: Double) -> GateResult {
        guard let pattern, !pattern.isEmpty else { return GateResult(exitCode: exitCode) }
        var result = GateResult(exitCode: exitCode, pattern: pattern)
        guard let regex = try? NSRegularExpression(pattern: pattern), regex.numberOfCaptureGroups > 0 else {
            return result
        }
        // The thread's own time, so that a loaded Mac does not change what a log says.
        let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + UInt64(seconds * 1e9)
        var steps = 0
        /// Every 64th step: an ordinary search reports at each character, and reading the clock there
        /// costs more than the search. 64 steps of the worst pattern are about 30 ms.
        func late() -> Bool {
            steps += 1
            return steps % 64 == 0 && clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) > end
        }
        var rest = log.utf8[...]
        while !rest.isEmpty {
            if result.failures.count >= mostFailures {
                result.cut = true
                break
            }
            let newline = rest.firstIndex(of: UInt8(ascii: "\n")) ?? rest.endIndex
            let whole = rest[..<newline]
            let seen = whole.prefix(longestLine)
            let line = String(decoding: seen, as: UTF8.self)
            rest = rest[newline...].dropFirst()

            var name = "", gaveUp = false
            // A short line can keep a bad pattern busy for years. Only `.reportProgress` calls back
            // in the middle of a match, where it can still be stopped.
            regex.enumerateMatches(in: line, options: .reportProgress,
                                   range: NSRange(location: 0, length: line.utf16.count)) { match, flags, stop in
                // Not every match has group 1: in `error|failed: (.+)` the first one may not.
                if let match, let range = Range(match.range(at: 1), in: line) {
                    name = line[range].trimmingCharacters(in: .whitespaces)
                }
                if !name.isEmpty {
                    stop.pointee = true
                } else if flags.contains(.internalError) || late() {
                    gaveUp = true
                    stop.pointee = true
                }
            }
            if !name.isEmpty {
                result.failures.insert(name)
            } else if seen.endIndex != whole.endIndex {
                result.cut = true   // the name may stand in the part that was not seen
            }
            if gaveUp || late() {
                result.cut = true
                break
            }
        }
        return result
    }
}

public enum GateVerdict: Equatable, Sendable {
    /// The last run was green. Nothing else is a pass.
    case pass
    /// Run the same merge once more.
    case again
    /// Run main without the branch.
    case testMain
    /// The branch broke these. Empty when the project has no failure pattern.
    case ours([String])
    /// Main fails these without the branch.
    case mainIsRed([String])
    /// Someone has to read the logs to say whose failure it is.
    case undecided
}

/// Whether a red test run is the branch's fault, main's, or nobody's.
public enum GateJudge {
    /// `runs` are those of one merge, oldest first.
    public static func judge(runs: [GateResult], main: GateResult?) -> GateVerdict {
        guard let last = runs.last else { return .again }
        if last.exitCode == 0 { return .pass }
        let red = runs.filter { $0.exitCode != 0 }.suffix(3)
        guard red.count > 1 else { return .again }

        let pattern = last.pattern
        let comparable = pattern != nil && red.allSatisfy { $0.pattern == pattern }
        /// What failed at least twice. A failure seen once can be a flaky test.
        var repeated: Set<String> = []
        if comparable {
            var once: Set<String> = []
            for run in red {
                repeated.formUnion(once.intersection(run.failures))
                once.formUnion(run.failures)
            }
        }
        if red.count == 2, comparable, repeated.isEmpty, red.allSatisfy({ !$0.failures.isEmpty }) { return .again }

        guard let main else { return .testMain }
        if main.exitCode == 0 {
            if red.allSatisfy({ $0.pattern == nil }) { return .ours([]) }
            return repeated.isEmpty ? .undecided : .ours(repeated.sorted())
        }
        guard main.pattern == pattern, !main.failures.isEmpty, !repeated.isEmpty else { return .undecided }
        let added = repeated.subtracting(main.failures)
        // Only a whole list of main's failures shows that main does not have one.
        if !added.isEmpty { return main.cut ? .undecided : .ours(added.sorted()) }
        // And only whole lists of the branch's show that it broke nothing else.
        let whole = !main.cut && red.allSatisfy { !$0.cut && !$0.failures.isEmpty }
        return whole ? .mainIsRed(main.failures.sorted()) : .undecided
    }
}
