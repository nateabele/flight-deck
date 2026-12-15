import Foundation

/// A command with a time limit and a size limit, its output kept up to either. It ends with the task
/// that asked for it, so a closed sheet leaves no `log show` running.
enum BugReportProcess {
    static func run(_ path: String, _ arguments: [String], seconds: TimeInterval, limit: Int = .max) async -> (output: Data, status: Int32, timedOut: Bool) {
        let running = Running()
        return await withTaskCancellationHandler {
            await withCheckedContinuation { done in
                DispatchQueue.global(qos: .userInitiated).async {
                    let process = Process(), pipe = Pipe()
                    process.executableURL = URL(fileURLWithPath: path)
                    process.arguments = arguments
                    process.standardOutput = pipe
                    process.standardError = FileHandle.nullDevice
                    guard running.start(process) else { return done.resume(returning: (Data(), -1, false)) }
                    let timer = DispatchWorkItem { running.stop(expired: true) }
                    DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + seconds, execute: timer)
                    var output = Data()
                    // Past the limit the oldest half goes, so what is kept is always the end.
                    while case let chunk = pipe.fileHandleForReading.availableData, !chunk.isEmpty {
                        output.append(chunk)
                        if output.count / 2 > limit { output = Data(output.suffix(limit)) }
                    }
                    process.waitUntilExit()
                    timer.cancel()
                    done.resume(returning: (output.count > limit ? Data(output.suffix(limit)) : output, process.terminationStatus, running.expired))
                }
            }
        } onCancel: { running.stop(expired: false) }
    }

    private final class Running: @unchecked Sendable {
        private let lock = NSLock()
        private var process: Process?
        private var isStopped = false, _expired = false
        var expired: Bool { lock.withLock { _expired } }

        func start(_ process: Process) -> Bool {
            lock.withLock {
                guard !isStopped, (try? process.run()) != nil else { return false }
                self.process = process
                return true
            }
        }

        func stop(expired: Bool) {
            lock.withLock {
                isStopped = true
                guard let process, process.isRunning else { return }
                _expired = expired
                process.terminate()
                // One that ignores the request would hold the report past its limit.
                DispatchQueue.global().asyncAfter(deadline: .now() + 1) { if process.isRunning { kill(process.processIdentifier, SIGKILL) } }
            }
        }
    }
}
