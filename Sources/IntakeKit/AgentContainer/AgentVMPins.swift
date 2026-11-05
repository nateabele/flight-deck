import CryptoKit
import Foundation

/// What the micro-VM runtime downloads on first use (planning v2 wave 2, stream H), each pinned
/// here and checked before use. `.github/workflows/agent-image.yml` builds and publishes the
/// agent image and the kernel; `scripts/agent-vm-pins.sh` writes their digests below from a run.
/// Until it has, the two `placeholder` values stand, the micro-VM counts as not published, and
/// agents run as before this stream (Docker, `AgentRuntimeChoice`).
public enum AgentVMPins {
    /// apple/containerization, pinned `exact` in project.yml. The vminit tag must match it.
    public static let containerization = "0.54.0"

    /// Not a digest: what the pins hold until the workflow has published.
    public static let placeholder = "PLACEHOLDER-run-scripts/agent-vm-pins.sh"

    /// The agent image: F's `Sources/IntakeKit/AgentContainer/Dockerfile`, built for
    /// linux/arm64 by the workflow and pushed to GHCR (public, pulled anonymously).
    public static let imageRepository = "ghcr.io/nateabele/flight-deck/agent"
    public static let imageDigest = placeholder

    /// The guest kernel, built by the workflow from Containerization's own `kernel/` config at
    /// `containerization`, and pushed to GHCR as a one-blob artifact: the blob's digest is the
    /// kernel's sha256. GPL-2.0; its source is `kernelSource`.
    public static let kernelRepository = "ghcr.io/nateabele/flight-deck/agent-kernel"
    public static let kernelSHA256 = placeholder
    /// The kernel's version and where its source and build configuration are (the GPL offer).
    public static let kernelVersion = "6.18.5"
    public static let kernelSource = URL(string: "https://github.com/nateabele/flight-deck/blob/master/docs/agent-vm-kernel-source.md")!

    /// Containerization's guest init (vminitd, Apache-2.0), published by Apple.
    public static let vminitRepository = "ghcr.io/apple/containerization/vminit"
    public static let vminitDigest = "sha256:ab76bf71fbedcbf67a54dc5f37b0acefd68b1ba090d93f752f8e27c9961a685c"

    /// Both of Flight Deck's own downloads are pinned to real digests.
    public static var published: Bool { isDigest(imageDigest) && isSHA256(kernelSHA256) }

    public static var imageReference: String { imageRepository + "@" + imageDigest }
    public static var vminitReference: String { vminitRepository + "@" + vminitDigest }

    /// `sha256:` and 64 lower-case hex.
    public static func isDigest(_ text: String) -> Bool {
        text.hasPrefix("sha256:") && isSHA256(String(text.dropFirst(7)))
    }

    public static func isSHA256(_ text: String) -> Bool {
        text.count == 64 && text.allSatisfy { ("0"..."9").contains($0) || ("a"..."f").contains($0) }
    }

    /// The file's sha256, lower-case hex, read in 1 MiB pieces. Nil when it can't be read.
    public static func sha256(of file: URL) -> String? {
        guard let handle = try? FileHandle(forReadingFrom: file) else { return nil }
        defer { try? handle.close() }
        var hasher = SHA256()
        do {
            while let chunk = try handle.read(upToCount: 1 << 20), !chunk.isEmpty { hasher.update(data: chunk) }
        } catch {
            return nil
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }

    /// The download is the pinned one. A placeholder pin verifies nothing.
    public static func verify(_ file: URL, sha256 expected: String) -> Bool {
        let bare = expected.hasPrefix("sha256:") ? String(expected.dropFirst(7)) : expected
        return isSHA256(bare) && sha256(of: file) == bare
    }

    /// Debug builds only: an agent image exported from local Docker as an OCI layout
    /// (`FD_AGENT_IMAGE_LOCAL`) and a kernel file (`FD_AGENT_KERNEL_LOCAL`), so tests run before
    /// anything is published. A Release build ignores both.
    public struct Local: Sendable, Equatable, Codable {
        public var imageLayout: String?
        public var kernel: String?

        public init(imageLayout: String? = nil, kernel: String? = nil) { self.imageLayout = imageLayout; self.kernel = kernel }

        public static func from(_ environment: [String: String]) -> Local? {
            #if DEBUG
            let local = Local(imageLayout: environment["FD_AGENT_IMAGE_LOCAL"].flatMap { $0.isEmpty ? nil : $0 },
                              kernel: environment["FD_AGENT_KERNEL_LOCAL"].flatMap { $0.isEmpty ? nil : $0 })
            return local.imageLayout == nil && local.kernel == nil ? nil : local
            #else
            return nil
            #endif
        }

        /// The layout's image: the digest of the first entry of its `index.json`.
        public var imageDigest: String? {
            guard let imageLayout,
                  let data = FileManager.default.contents(atPath: imageLayout + "/index.json"),
                  let index = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let first = (index["manifests"] as? [[String: Any]])?.first,
                  let digest = first["digest"] as? String, AgentVMPins.isDigest(digest) else { return nil }
            return digest
        }
    }

    /// What one supply must hold: the kernel's sha256 and the image's digest, from the pins or
    /// the local overrides. Nil when there is nothing to supply from (pins not published and no
    /// override).
    public struct Expected: Sendable, Equatable, Codable {
        public var kernelSHA256: String
        public var imageDigest: String
        public var vminitDigest: String
        /// Where each comes from: a local file or layout, or nil for the registry.
        public var local: Local?
    }

    public static func expected(local: Local?) -> Expected? {
        let kernel = local?.kernel.flatMap { sha256(of: URL(fileURLWithPath: $0)) } ?? (isSHA256(kernelSHA256) ? kernelSHA256 : nil)
        let image = local?.imageDigest ?? (isDigest(imageDigest) ? imageDigest : nil)
        guard let kernel, let image else { return nil }
        return Expected(kernelSHA256: kernel, imageDigest: image, vminitDigest: vminitDigest, local: local)
    }
}
