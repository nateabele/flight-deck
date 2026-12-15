import Combine

/// What is wrong with the projects' git hooks now, in a sentence for each, by the project's path.
/// `HookCutover` keeps it, and the sidebar shows it.
@MainActor
final class HookWarnings: ObservableObject {
    static let shared = HookWarnings()
    @Published private(set) var sentences: [String: String] = [:]

    func set(_ sentence: String?, for project: String) {
        if sentences[project] != sentence { sentences[project] = sentence }
    }
}
