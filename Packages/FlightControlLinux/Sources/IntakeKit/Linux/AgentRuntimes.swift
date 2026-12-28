import Foundation

// The two agent runtimes that only a Mac has. Types with the same names, so that `AgentSandbox` and
// `AgentContainer` compile as they are; neither ever says that it can run anything.

/// On a Mac: a Linux micro-VM for each planning turn, over Virtualization.framework.
public struct AgentMicroVM: Sendable {
    public struct Ready: Sendable, Equatable {}
    public enum Availability: Sendable, Equatable { case unsupported(String), ready(Ready), failing(String) }

    public static let system = AgentMicroVM()
    let root = FileManager.default.temporaryDirectory

    public func availability() -> Availability { .unsupported("micro-VMs for agents need a Mac") }
    static func sweep(root: URL, tempRoot: URL) {}
    func launch(_ command: (executable: String, arguments: [String], unsetEnvironment: [String]), environment: [String: String], cwd: URL,
                policy: AgentSandboxPolicy, ready: Ready, scratch: URL, userHome: URL) throws(AgentContainerError) -> AgentLaunch {
        throw .unavailable("micro-VMs for agents need a Mac")
    }
}

/// On a Mac: the login proxy for a local model, over Network.framework. Here it never starts, so a turn that
/// needs one is refused with this reason.
public final class AgentLoginProxy: @unchecked Sendable {
    struct Limits: Sendable { var connections = 0 }
    enum ProxyError: Error { case needsAMac }
    let limits = Limits()
    public var refusals: [String] { [] }

    public init(loopbackRules: AgentProxyRules) {}
    public convenience init(socketPath: String, rules: AgentProxyRules) { self.init(loopbackRules: rules) }
    public func start() throws { throw ProxyError.needsAMac }
    public func startLoopback() throws -> UInt16 { throw ProxyError.needsAMac }
    public func serve(connection client: Int32) { close(client) }
    public func stop() {}
    static func writeAll(_ fd: Int32, _ data: Data) -> Bool { false }
}
