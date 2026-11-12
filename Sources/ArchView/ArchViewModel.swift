import Combine
import FleetKit
import SwiftUI

/// A task that cites an entry, as the plan's chip shows it (`T-4`); selecting it selects `taskID`.
struct ArchTaskChip: Equatable, Hashable {
    let taskID: String
    let label: String
}

/// Where the viewer is drawn: inline in the plan on the Mac, in the task inspector (compact: no
/// title, the filter on its own line, every row open, scoped to a task) or on the phone.
enum ArchViewStyle: Equatable {
    case plan, inspector, phone
}

/// The viewer's observable state: `ArchViewState` (FleetKit, tested) plus what only a drawing
/// needs: the task chips, the callbacks, the height it reports. The Mac keeps one per block
/// across restyles, so a block keeps its filter and open rows while the plan is edited around it.
@MainActor
final class ArchViewModel: ObservableObject {
    @Published var state: ArchViewState
    let style: ArchViewStyle
    /// Task chips by entry key (see `showsChips`).
    var taskChips: [String: [ArchTaskChip]] = [:] {
        didSet { if taskChips != oldValue { chipMemo = [:]; objectWillChange.send() } }
    }
    /// Selecting a chip's task (Mac). Nil on the phone, where chips show and do nothing.
    var onSelectTask: ((String) -> Void)?
    /// The viewer's content height, reported as rows open and close and as the filter changes.
    var onHeight: ((CGFloat) -> Void)?
    private(set) var height: CGFloat = 0

    private var chipMemo: [Int: [ArchTaskChip]] = [:]

    init(outline: ArchOutline, style: ArchViewStyle, scope: Set<String>? = nil) {
        self.style = style
        state = ArchViewState(outline: outline, opensAll: style == .inspector, scope: scope)
    }

    convenience init(body: String, style: ArchViewStyle, scope: Set<String>? = nil) {
        self.init(outline: ArchOutline.parse(body), style: style, scope: scope)
    }

    var isCompact: Bool { style == .inspector }
    /// The tasks' chips show in the plan and on the phone, and in the inspector's whole-plan view; not in its task-scoped one.
    var showsChips: Bool { style != .inspector || state.scope == nil }

    /// A new parse of the block's text (the plan was edited); nothing is re-parsed otherwise.
    func update(body: String) {
        let outline = ArchOutline.parse(body)
        guard outline != state.outline else { return }
        state.update(outline: outline)
        chipMemo = [:]
    }

    func reportHeight(_ new: CGFloat) {
        guard abs(new - height) > 0.5 else { return }
        height = new
        onHeight?(new)
    }

    /// A task chip was chosen: the Mac selects the task; on the phone nothing is set and nothing happens.
    func select(_ chip: ArchTaskChip) { onSelectTask?(chip.taskID) }

    /// ⌥-click opens or closes the whole branch (Mac).
    func toggle(_ e: ArchOutline.Entry, branch: Bool) { state.toggle(e, branch: branch) }

    /// The tasks citing `e`: a module's or package's own key, and for a symbol its own and every
    /// entry under it (a function's chip shows the task that cites the function or one of its calls).
    func chips(for e: ArchOutline.Entry) -> [ArchTaskChip] {
        guard showsChips, !taskChips.isEmpty else { return [] }
        if let hit = chipMemo[e.id] { return hit }
        let deep: Bool
        switch e.kind {
        case .package, .member, .param, .call, .returns: chipMemo[e.id] = []; return []
        case .module: deep = false
        default: deep = true
        }
        var seen = Set<ArchTaskChip>(), out: [ArchTaskChip] = []
        func collect(_ x: ArchOutline.Entry) {
            for chip in x.key.flatMap({ taskChips[$0] }) ?? [] where seen.insert(chip).inserted { out.append(chip) }
            if deep { x.contents.forEach(collect) }
        }
        collect(e)
        chipMemo[e.id] = out
        return out
    }
}
