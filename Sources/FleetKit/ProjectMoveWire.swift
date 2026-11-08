// `session.move`: the local control socket's request for moving one tab's conversation into
// another project (`flightdeck move`). The Mac files the tab under the project, moves the
// agent's transcript into that project's directory, and resumes the agent there, in the same
// tab. Answered BEFORE the move starts, like `account.switch`: the agent that asked may be the
// one the move retires.
//
//     session.move    {session, projectPath}    projectMoved {moved:{WireProjectMoveResult}}
//
// Local only, like `account.switch`.

/// The answer to `session.move`. `ok` false is a refusal and nothing was or will be done; `ok`
/// true with no `to` is "already there"; `to` is the path of the project the tab is moving to.
public struct WireProjectMoveResult: Codable, Equatable, Sendable {
    public var ok: Bool
    public var message: String
    public var to: String?

    public init(ok: Bool, message: String, to: String? = nil) {
        self.ok = ok; self.message = message; self.to = to
    }
}
