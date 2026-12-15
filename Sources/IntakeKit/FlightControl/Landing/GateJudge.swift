import Foundation

/// How one run of the project's test command ended.
public struct GateResult: Codable, Equatable, Sendable {
    /// Bytes of one log line that the pattern sees.
    static let longestLine = 4096
    /// Names kept from one log. A set this large was cut, so a name missing from it proves nothing.
    static let mostFailures = 500
    /// Processor seconds for one log. 50 MB of ordinary lines take 1 to 5, by the kind of core.
    static let readingTime = 10.0

    public var exitCode: Int32
    /// What the pattern named. Empty when nothing could be named.
    public var failures: Set<String>

    public init(exitCode: Int32, failures: Set<String> = []) {
        self.exitCode = exitCode
        self.failures = failures
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        exitCode = try c.decode(Int32.self, forKey: .exitCode)
        failures = try c.decodeIfPresent(Set<String>.self, forKey: .failures) ?? []
    }

    /// Group 1 of each log line that matches `pattern` names one failure. A pattern that is invalid,
    /// has no group 1 or is too slow names none. It can take `readingTime`, so not on the main actor.
    public static func read(exitCode: Int32, log: String, pattern: String?) -> GateResult {
        read(exitCode: exitCode, log: log, pattern: pattern, within: readingTime)
    }

    static func read(exitCode: Int32, log: String, pattern: String?, within seconds: Double) -> GateResult {
        let unnamed = GateResult(exitCode: exitCode)
        guard let pattern, let regex = try? NSRegularExpression(pattern: pattern), regex.numberOfCaptureGroups > 0 else {
            return unnamed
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
        var failures: Set<String> = []
        var rest = log.utf8[...]
        while !rest.isEmpty, failures.count < mostFailures {
            let newline = rest.firstIndex(of: UInt8(ascii: "\n")) ?? rest.endIndex
            let line = String(decoding: rest[..<newline].prefix(longestLine), as: UTF8.self)
            rest = rest[newline...].dropFirst()

            var gaveUp = false
            // A short line can keep a bad pattern busy for years. Only `.reportProgress` calls back
            // in the middle of a match, where it can still be stopped.
            regex.enumerateMatches(in: line, options: .reportProgress,
                                   range: NSRange(location: 0, length: line.utf16.count)) { match, flags, stop in
                if let match {
                    if let range = Range(match.range(at: 1), in: line) {
                        let name = line[range].trimmingCharacters(in: .whitespaces)
                        if !name.isEmpty { failures.insert(name) }
                    }
                    stop.pointee = true
                } else if flags.contains(.internalError) || late() {
                    gaveUp = true
                    stop.pointee = true
                }
            }
            // Not the names read so far: with half a list, two runs can seem to share no failure,
            // and that reads as a pass.
            if gaveUp || late() { return unnamed }
        }
        return GateResult(exitCode: exitCode, failures: failures)
    }

    /// Whether `failures` can be taken for everything that failed.
    fileprivate var namesAll: Bool { !failures.isEmpty && failures.count < Self.mostFailures }
}

public enum GateVerdict: Equatable, Sendable {
    case pass
    /// Run the same merge once more.
    case again
    /// Run main without the branch.
    case testMain
    /// The branch broke these. Empty when the log names nothing.
    case ours([String])
    /// Main fails these without the branch.
    case mainIsRed([String])
    /// The exit codes alone cannot say whose failure it is.
    case undecided
}

/// Whether a red test run is the branch's fault, main's, or nobody's.
public enum GateJudge {
    /// `runs` are those of one merge, oldest first. All results must be read with `pattern`: names
    /// from two patterns never match, and that reads as a flaky test.
    public static func judge(runs: [GateResult], main: GateResult?, pattern: String?) -> GateVerdict {
        guard let last = runs.last else { return .again }
        if last.exitCode == 0 { return .pass }
        let red = runs.filter { $0.exitCode != 0 }.suffix(2)
        guard red.count == 2, let first = red.first else { return .again }

        let shared = first.failures.intersection(last.failures)
        let named = pattern != nil && first.namesAll && last.namesAll
        if named, shared.isEmpty { return .pass }

        guard let main else { return .testMain }
        if main.exitCode == 0 { return .ours(shared.sorted()) }
        guard named, main.namesAll else { return .undecided }
        let added = shared.subtracting(main.failures)
        return added.isEmpty ? .mainIsRed(main.failures.sorted()) : .ours(added.sorted())
    }
}
