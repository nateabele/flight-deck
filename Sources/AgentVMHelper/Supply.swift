import Containerization
import ContainerizationExtras
import ContainerizationOCI
import Foundation
import IntakeKit

/// The micro-VM's first-use supply, each piece checked against its pin before it is used:
/// - the kernel (GHCR blob, anonymous; its digest is its sha256), or a local file (Debug);
/// - Containerization's vminit image (GHCR, Apple's), turned into `store/initfs-<digest>.ext4`;
/// - the agent image (GHCR, by digest), or an OCI layout exported from local Docker (Debug);
/// - the base ext4 every turn clones, unpacked once from the image.
/// One `prepare` at a time (`prepare.lock`); progress in `status.json`; `ready.json` last.
enum Supply {
    static func prepare(root: URL, imageLayout: String?, kernel localKernel: String?) async -> Int32 {
        let fm = FileManager.default
        try? fm.createDirectory(at: root, withIntermediateDirectories: true)
        let lock = open(root.appendingPathComponent("prepare.lock").path, O_RDWR | O_CREAT | O_CLOEXEC, 0o600)
        guard lock >= 0 else { return 1 }
        defer { close(lock) }
        guard flock(lock, LOCK_EX | LOCK_NB) == 0 else { return 0 }
        let reporter = Reporter(file: root.appendingPathComponent("status.json"))
        let local = AgentVMPins.Local(imageLayout: imageLayout, kernel: localKernel)
        guard let expected = AgentVMPins.expected(local: local.imageLayout == nil && local.kernel == nil ? nil : local) else {
            reporter.failed("Flight Deck's agent VM image isn't published yet")
            return 1
        }
        do {
            // 1. The kernel.
            reporter.step("downloading the Linux kernel")
            let kernelName = "vmlinux-" + expected.kernelSHA256.prefix(16)
            let kernelFile = root.appendingPathComponent(kernelName)
            if !AgentVMPins.verify(kernelFile, sha256: expected.kernelSHA256) {
                let partial = root.appendingPathComponent(kernelName + ".partial")
                try? fm.removeItem(at: partial)
                if let localKernel { try fm.copyItem(at: URL(fileURLWithPath: localKernel), to: partial) } else {
                    try await Registry.blob(repository: AgentVMPins.kernelRepository, digest: "sha256:" + expected.kernelSHA256, to: partial)
                }
                guard AgentVMPins.verify(partial, sha256: expected.kernelSHA256) else {
                    try? fm.removeItem(at: partial)
                    throw SupplyError("the downloaded kernel doesn't match its pin")
                }
                try? fm.removeItem(at: kernelFile)
                try fm.moveItem(at: partial, to: kernelFile)
            }

            // 2. The init filesystem.
            reporter.step("downloading the VM's init")
            let store = try ImageStore(path: root.appendingPathComponent("store"))
            // Named after the vminit pin (review H-3): a changed pin is a new file, never the old one.
            let initfsName = AgentMicroVM.initfsName(vminitDigest: expected.vminitDigest)
            let initfs = store.path.appendingPathComponent(initfsName)
            let initImage = try await store.getInitImage(reference: AgentVMPins.vminitReference, progress: reporter.progress)
            guard try await store.get(reference: AgentVMPins.vminitReference).digest == expected.vminitDigest else { throw SupplyError("the VM's init doesn't match its pin") }
            if !fm.fileExists(atPath: initfs.path) {
                let partial = store.path.appendingPathComponent(initfsName + ".partial")
                try? fm.removeItem(at: partial)
                _ = try await initImage.initBlock(at: partial, for: .linuxArm)
                try fm.moveItem(at: partial, to: initfs)
            }

            // 3. The agent image.
            reporter.step("downloading the agent image")
            let image: Containerization.Image
            if let imageLayout {
                let loaded = try await store.load(from: URL(fileURLWithPath: imageLayout), progress: reporter.progress)
                guard let first = loaded.first(where: { $0.digest == expected.imageDigest }) ?? loaded.first else {
                    throw SupplyError("the local image layout holds no image")
                }
                image = first
            } else {
                image = try await store.pull(reference: AgentVMPins.imageReference, platform: .init(arch: "arm64", os: "linux"),
                                             progress: reporter.progress)
            }
            guard image.digest == expected.imageDigest else {
                throw SupplyError("the agent image doesn't match its pin (\(image.digest))")
            }

            // 4. The base ext4, unpacked once.
            reporter.step("unpacking the agent image")
            let baseName = "agent-base-" + expected.imageDigest.dropFirst(7).prefix(16) + ".ext4"
            let base = root.appendingPathComponent(baseName)
            if !fm.fileExists(atPath: base.path) {
                let partial = root.appendingPathComponent(baseName + ".partial")
                try? fm.removeItem(at: partial)
                _ = try await EXT4Unpacker(capacityInBytes: 8.gib()).unpack(image, for: .init(arch: "arm64", os: "linux"), at: partial,
                                                                          progress: reporter.progress)
                try fm.moveItem(at: partial, to: base)
            }

            let manifest = AgentMicroVM.Manifest(expected: expected, kernel: kernelName, initfs: initfsName, base: baseName,
                                                 imageReference: image.reference)
            try JSONEncoder().encode(manifest).write(to: root.appendingPathComponent("ready.json"), options: .atomic)
            // An older supply's kernel and base are no use now.
            for name in (try? fm.contentsOfDirectory(atPath: root.path)) ?? []
            where (name.hasPrefix("vmlinux-") && name != kernelName) || (name.hasPrefix("agent-base-") && name != baseName) {
                try? fm.removeItem(at: root.appendingPathComponent(name))
            }
            // So is an init filesystem of another pin, or the unkeyed one earlier builds made.
            for name in (try? fm.contentsOfDirectory(atPath: store.path.path)) ?? []
            where name.hasPrefix("initfs") && name.hasSuffix(".ext4") && name != initfsName {
                try? fm.removeItem(at: store.path.appendingPathComponent(name))
            }
            reporter.ready()
            return 0
        } catch {
            reporter.failed("\(error)")
            return 1
        }
    }

    struct SupplyError: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    /// `status.json`, rewritten as the steps and their bytes go by.
    final class Reporter: @unchecked Sendable {
        let file: URL
        private let lock = NSLock()
        private var stepName = ""
        private var done: Int64 = 0
        private var total: Int64 = 0
        private var written = Date.distantPast

        init(file: URL) { self.file = file }

        private func write(_ status: AgentMicroVM.Status) {
            let encoder = JSONEncoder()
            encoder.dateEncodingStrategy = .iso8601
            try? encoder.encode(status).write(to: file, options: .atomic)
        }

        func step(_ name: String) {
            lock.lock(); stepName = name; done = 0; total = 0; written = Date(); lock.unlock()
            print("flightdeck-agent-vm: \(name)")
            write(.init(state: .preparing, step: name))
        }

        var progress: ProgressHandler {
            { [self] events in
                lock.lock()
                for event in events {
                    switch event {
                    case .addSize(let n): done += n
                    case .addTotalSize(let n): total += n
                    default: break
                    }
                }
                let due = Date().timeIntervalSince(written) > 1
                if due { written = Date() }
                let status = AgentMicroVM.Status(state: .preparing, step: stepName,
                                                 fraction: total > 0 ? min(1, Double(done) / Double(total)) : nil)
                lock.unlock()
                if due { write(status) }
            }
        }

        func ready() { write(.init(state: .ready)) }

        func failed(_ why: String) {
            FileHandle.standardError.write(Data("flightdeck-agent-vm: prepare failed: \(why)\n".utf8))
            write(.init(state: .failed, why: why))
        }
    }
}

/// One blob from a public registry (GHCR), anonymously: a pull token for the repository, then
/// the blob, which the registry redirects to its storage.
enum Registry {
    static func blob(repository: String, digest: String, to file: URL) async throws {
        let parts = repository.split(separator: "/", maxSplits: 1)
        guard parts.count == 2 else { throw Supply.SupplyError("bad repository \(repository)") }
        let host = String(parts[0]), name = String(parts[1])
        let session = URLSession(configuration: .ephemeral)
        var tokenURL = URLComponents(string: "https://\(host)/token")!
        tokenURL.queryItems = [URLQueryItem(name: "scope", value: "repository:\(name):pull")]
        var tokenRequest = URLRequest(url: tokenURL.url!)
        tokenRequest.timeoutInterval = 60
        let (tokenData, _) = try await session.data(for: tokenRequest)
        guard let token = ((try? JSONSerialization.jsonObject(with: tokenData)) as? [String: Any])?["token"] as? String else {
            throw Supply.SupplyError("\(host) gave no pull token for \(name)")
        }
        var request = URLRequest(url: URL(string: "https://\(host)/v2/\(name)/blobs/\(digest)")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.timeoutInterval = 600
        let (downloaded, response) = try await session.download(for: request)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw Supply.SupplyError("\(host) answered \((response as? HTTPURLResponse)?.statusCode ?? 0) for the kernel")
        }
        try FileManager.default.moveItem(at: downloaded, to: file)
    }
}
