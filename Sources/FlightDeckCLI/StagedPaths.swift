import Foundation

/// The files a commit is about to change. Read here, in the process git's hook started, because
/// `git commit -a` and `git commit -- FILE` commit a temporary index that only the hook's own
/// environment names (`GIT_INDEX_FILE`).
public enum StagedPaths {
    struct GitFailed: Error, CustomStringConvertible { let description: String }

    /// The checkout, and the paths relative to it.
    public static func read(in directory: URL) throws -> (checkout: String, paths: [String]) {
        try read(in: directory, environment: ProcessInfo.processInfo.environment)
    }

    static func read(in directory: URL, environment: [String: String]) throws -> (checkout: String, paths: [String]) {
        let answer = try git(["rev-parse", "--show-toplevel", "--git-path", "MERGE_HEAD"], in: directory, environment)
        let lines = text(answer).split(separator: "\n").map(String.init)
        guard lines.count == 2 else { throw GitFailed(description: "git did not name the checkout") }
        func changed(since parent: [String]) throws -> [String] {
            // `diff.relative` would leave out what is not in this folder.
            try git(["--no-optional-locks", "-c", "diff.relative=false", "diff", "--cached", "--name-only", "-z", "--no-renames"] + parent + ["--"],
                    in: directory, environment).split(separator: 0).map(text)
        }
        var paths = try changed(since: [])
        // A merge brings in the other side's commits. Only a file unlike every side is this commit's own.
        let mergeHead = lines[1].hasPrefix("/") ? lines[1] : directory.path + "/" + lines[1]
        let merging = try? String(contentsOfFile: mergeHead, encoding: .utf8)
        for parent in (merging ?? "").split(whereSeparator: \.isNewline) where !paths.isEmpty {
            let unlike = Set(try changed(since: [String(parent)]))
            paths.removeAll { !unlike.contains($0) }
        }
        return (lines[0], paths)
    }

    /// The checkout `directory` is in, or nil.
    static func checkout(of directory: URL, environment: [String: String] = ProcessInfo.processInfo.environment) -> String? {
        guard let answer = try? git(["rev-parse", "--show-toplevel"], in: directory, environment) else { return nil }
        return text(answer).split(separator: "\n").first.map(String.init)
    }

    private static func text<Bytes: Collection>(_ bytes: Bytes) -> String where Bytes.Element == UInt8 {
        String(decoding: bytes, as: UTF8.self)
    }

    private static func git(_ arguments: [String], in directory: URL, _ environment: [String: String]) throws -> Data {
        let process = Process(), pipe = Pipe()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        process.arguments = ["git"] + arguments
        process.currentDirectoryURL = directory
        process.environment = environment
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        try process.run()
        let output = (try pipe.fileHandleForReading.readToEnd()) ?? Data()
        process.waitUntilExit()
        guard process.terminationReason == .exit, process.terminationStatus == 0 else {
            throw GitFailed(description: "git failed in \(directory.path)")
        }
        return output
    }
}
