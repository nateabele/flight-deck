import Foundation

/// Expands a tool against the current selection and launches it. The single path both the
/// Tools menu and the floating overlay go through, so the two cannot drift.
@MainActor
enum ToolRunner {
    static func run(
        _ tool: ToolDefinition,
        store: SessionStore,
        launcher: ToolLaunching
    ) {
        // No selection means no working directory. The menu item and the overlay button are
        // both disabled in that state, so this is a backstop rather than the usual route.
        guard let session = store.toolContext() else { return }
        let (context, directory) = aimed(tool, at: store.shownDocument, from: session)
        // The account overlay is applied HERE, not inside `ShellToolLauncher.configured(_:)`'s
        // `environment` closure — that closure is built once per launcher and takes no
        // session, so it has no way to know which account the *selected* session runs as. This
        // call site is the one place a `ToolContext` for that session already exists, which is
        // what makes it correct rather than merely convenient.
        launcher.launch(
            command: ToolTemplate.expand(tool.command, in: context),
            in: directory,
            named: tool.name,
            environmentOverrides: context.accountEnvironment
        )
    }

    /// ⌘O, the editor's chord, while the bookmark reader shows a document: the editor opens the
    /// document, not the session's folder the reader is covering. `${cwd}` is what the stock
    /// Editor tool (`$EDITOR ${cwd}`) passes, so it is the one value swapped; the command still
    /// runs in the document's folder, where an editor that opens its argument relative to the
    /// directory finds it. Every other tool, and ⌘O with no document, is unchanged.
    static func aimed(_ tool: ToolDefinition, at document: URL?, from context: ToolContext) -> (context: ToolContext, directory: String) {
        guard let document, tool.shortcut == editorShortcut else { return (context, context.workingDirectory) }
        var aimed = context
        aimed.workingDirectory = document.path
        return (aimed, document.deletingLastPathComponent().path)
    }

    static let editorShortcut = ToolShortcut(key: "o", modifiers: [.command])
}
