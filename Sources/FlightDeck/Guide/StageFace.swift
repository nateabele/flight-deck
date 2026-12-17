import AppKit
import GuideKit

// What the stage says, offers and shows for each state of its model, and where it goes in the window.
// No views here: `StagePanel` draws what these decide, and the tests read them.

/// Flight Control has a view of the same name in this module, which would win.
typealias StageSection = GuideKit.PlanSection

// MARK: - What it says

struct StageFace: Equatable {
    enum Lamp: Equatable { case theirs, working, asking }
    enum Approve: Equatable {
        case plan(digest: String)
        case change(digest: String, canKeepOld: Bool)

        var digest: String {
            switch self {
            case .plan(let digest), .change(let digest, _): digest
            }
        }
    }

    var lamp = Lamp.theirs
    /// Whose turn it is, in one line. VoiceOver announces it when it changes.
    var line: String
    var detail: String?
    var keys: [GuideKey] = []
    /// The person's own words are in the prompt, so a key would type over them.
    var keysAreDimmed = false
    var approve: Approve?

    /// `agent` is the name on the tab: the person sees Claude, or whichever they run. `isFolded` when the
    /// plan is not on screen, where it can be read but not approved.
    init(turn: GuideStage.Turn, keys: [GuideKey], saying: String? = nil, building: String? = nil,
         approval: GuideStage.Approval = .notReady, canKeepOldPlan: Bool = false, hasProduct: Bool = false, isFolded: Bool = false,
         isStopped: Bool = false, trouble: GuideStage.Trouble? = nil, agent: String = "Claude") {
        switch turn {
        case .dialog:
            // Nothing else is offered: whatever it asks in the terminal comes first.
            lamp = .asking
            self.keys = keys
            line = keys.isEmpty ? "\(agent) is asking you something in the terminal." : "\(agent) needs an answer."
            // Somebody who has never used a terminal cannot see that its lists are not for the mouse.
            detail = keys.isEmpty ? "Choose with the arrow keys, then press Return." : "Press one, or answer in the terminal."
            // Folded, a key has no room for its note, and this one is why the answer is an easy one.
            if isFolded, keys.first?.note == GuideStage.newFolderNote { detail = GuideStage.newFolderNote }
            return
        case .working:
            lamp = .working
            if isStopped {
                line = "Stopping…"
            } else if let saying {
                line = "Saying it for you"
                detail = "“\(saying)”"
            } else if let building {
                line = building
                detail = "\(agent) is building. Nothing for you to do."
            } else {
                line = "\(agent) is working"
                detail = "Nothing for you to do right now."
            }
        case .typing:
            if isStopped {
                // Stopped before it had said a word, claude puts the message back to be changed. With "Press
                // Return to send yours" over a dim "Carry on", nobody could tell that it had stopped.
                line = "Stopped"
                detail = "Your words are back in the terminal. Change them, or press Return to send them again."
                break
            }
            line = "Press Return to send yours."
            self.keys = keys
            keysAreDimmed = true
        case .theirs:
            self.keys = keys
            line = "Your turn"
            detail = keys.isEmpty ? "Type in the terminal."
                : keys == StageRules.openingKeys ? "Say it in the terminal, in your own words." : "Press one, or type your own."
            if hasProduct { line = "Try it, then say what’s next" }
            if isStopped { (line, detail) = ("Stopped", "Say what to do instead, or press one.") }
        }
        switch approval {
        case .ready(let digest):
            approve = .plan(digest: digest)
            if turn == .theirs { (line, detail) = ("Does the plan look right?", isFolded ? "Read it, then say yes or what to change." : "Press Looks right, or say what to change.") }
        case .changed(let digest):
            approve = .change(digest: digest, canKeepOld: canKeepOldPlan)
            if turn == .theirs { (line, detail) = ("The plan changed", "Nothing new is built until you say.") }
        case .notReady, .approved: break
        }
        // Over everything else that may be theirs to do: none of it gets an answer until this is put right.
        guard turn == .theirs, let trouble else { return }
        switch trouble {
        case .signedOut:
            lamp = .asking
            (line, detail) = ("\(agent) is not signed in", "Type /login in the terminal, then press Return.")
        case .failed: (line, detail) = ("\(agent) could not answer", "Try again. The terminal says what went wrong.")
        }
    }

    @MainActor
    init(_ stage: GuideStage, isFolded: Bool = false, agent: String) {
        self.init(turn: stage.turn, keys: stage.keys, saying: stage.saying, building: stage.building, approval: stage.approval,
                  canKeepOldPlan: stage.canKeepOldPlan, hasProduct: stage.product != nil, isFolded: isFolded, isStopped: stage.isStopped,
                  trouble: stage.trouble, agent: agent)
    }
}

/// Which of the two the panel shows once there is a product.
enum StageSurface: Equatable {
    case plan, product

    /// `asked` is what the person last chose, and lasts until there is news. A plan that waits for
    /// their approval comes forward by itself: behind the product nobody would see it.
    static func shown(product: URL?, approval: GuideStage.Approval, asked: StageSurface?) -> StageSurface {
        guard product != nil else { return .plan }
        if let asked { return asked }
        switch approval {
        case .ready, .changed: return .plan
        case .notReady, .approved: return .product
        }
    }
}

// MARK: - The plan's rows

/// One part of the plan as it is drawn.
struct StageRow: Identifiable, Equatable {
    enum Mark: Equatable { case changed, added, removed }

    let section: StageSection
    /// The approved words, when these are not them.
    let before: StageSection?
    var id: String { section.id }
    var title: String { section.title }
    var mark: Mark? {
        guard let before else { return nil }
        return before.isEmpty ? .added : (section.isEmpty ? .removed : .changed)
    }

    /// Every section, and every change: a part that was taken out is in no section any more, and
    /// approving a plan that says nothing of it would be approving that unseen.
    static func rows(plan: [StageSection], changes: [GuideStage.Change]) -> [StageRow] {
        let before = Dictionary(changes.map { ($0.id, $0.before) }, uniquingKeysWith: { first, _ in first })
        let shown = Set(plan.map(\.id))
        let extra = changes.filter { !shown.contains($0.id) }.map { StageRow(section: $0.after, before: $0.before) }
        // A new name goes under the name.
        return extra.filter { $0.id == "name" } + plan.map { StageRow(section: $0, before: before[$0.id]) } + extra.filter { $0.id != "name" }
    }

    /// Where the plane is going: the first part that nothing is settled about.
    static func next(in rows: [StageRow]) -> StageRow? { rows.first { $0.section.isEmpty && $0.mark == nil } }

    /// For VoiceOver, which cannot hear that words are struck out.
    var spoken: String {
        switch mark {
        case nil: section.isEmpty ? "Nothing yet" : section.text
        case .added: "New: \(section.text)"
        case .removed: "Taken out. It was: \(before?.text ?? "")"
        case .changed: "Changed. It was: \(before?.text ?? ""). Now: \(section.text)"
        }
    }
}

/// A line of the brief. The marker hangs beside the words; nothing of the line is left out, because the
/// person approves the file and not a summary of it (`BriefText`).
struct StageLine: Equatable {
    var indent = 0
    var marker: String?
    var text: String

    static func lines(of text: String) -> [StageLine] {
        text.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline).map { line in
            let space = line.prefix(while: \.isWhitespace), rest = line.dropFirst(space.count)
            let marker = BriefText.listMarker(rest)
            guard !marker.isEmpty else { return StageLine(text: BriefText.visible(rest)) }
            return StageLine(indent: min(space.reduce(0) { $0 + ($1 == "\t" ? 2 : 1) } / 2, 4),
                             marker: "-*+".contains(marker) ? "•" : marker,
                             text: BriefText.visible(rest.dropFirst(marker.count + 1)))
        }
    }
}

// MARK: - Where it goes

/// Beside the terminal, or folded under it. Decided from the whole width only, so that nothing the
/// stage shows can change the terminal's size.
enum StageArrangement: Equatable {
    case beside(panel: CGFloat)
    case folded(console: CGFloat)

    /// What the terminal always keeps, and libghostty's padding on both sides of it.
    static let columns = 80.0, padding = 8.0
    static let narrowest = 340.0, widest = 520.0
    /// Before the terminal has been measured: its default font's cell.
    static let usualCell = 8.0

    /// What the terminal keeps when the person makes the panel wider themselves. Claude's screens hold
    /// together at 50 columns, and 80 would leave a window of the usual size nothing to drag.
    static let fewestColumns = 50.0

    /// `wanted` is the width the person dragged it to.
    static func fit(width: CGFloat, cell: CGFloat?, scale: CGFloat, wanted: CGFloat? = nil) -> StageArrangement {
        let room = width - (cell ?? usualCell) * columns - padding
        guard room >= narrowest * scale else { return .folded(console: foldedHeight(scale)) }
        if let wanted {
            let cell = cell ?? usualCell, most = width - cell * fewestColumns - padding
            let panel = min(max(wanted, narrowest * scale), most)
            // To whole columns of the terminal, so that a drag reflows its grid once a column and not at every point.
            let columns = ((width - panel - padding) / cell).rounded()
            return .beside(panel: min(max(width - padding - columns * cell, narrowest * scale), most).rounded(.down))
        }
        return .beside(panel: min(max(width * 0.4, narrowest * scale), room, widest * scale).rounded(.down))
    }

    /// What a window needs for the sidebar, 80 columns and a plan that reads well.
    static let roomy = CGSize(width: 1360, height: 860)

    /// `window` grown until the plan stands beside the terminal, as far as `screen` has room, and never
    /// made smaller. The app's first window is 1000 points wide, where the plan folds: a person who had
    /// just said that they do not write code never saw it.
    static func roomy(_ window: CGRect, in screen: CGRect) -> CGRect {
        let width = max(window.width, min(roomy.width, screen.width)), height = max(window.height, min(roomy.height, screen.height))
        func place(_ middle: CGFloat, _ length: CGFloat, _ from: CGFloat, _ to: CGFloat) -> CGFloat {
            length >= to - from ? from : min(max(middle - length / 2, from), to - length)
        }
        guard width > window.width || height > window.height else { return window }
        return CGRect(x: place(window.midX, width, screen.minX, screen.maxX).rounded(), y: place(window.midY, height, screen.minY, screen.maxY).rounded(),
                      width: width, height: height)
    }

    /// One height whatever is on it. The terminal sits on top of it, and would reflow with every turn
    /// if the strip grew and shrank with its keys.
    static func foldedHeight(_ scale: CGFloat) -> CGFloat { (174 * scale).rounded() }
}

/// The size of the stage's words. macOS has no text size of its own that apps can read, so it follows
/// the one the person set here: View ▸ Bigger.
enum StageScale {
    static func of(fontSize: Float?, default usual: Float) -> CGFloat {
        guard let fontSize, usual > 0 else { return 1 }
        return min(max(CGFloat(fontSize / usual), 0.9), 1.6)
    }
}

// MARK: - The keys' places

/// How the keys stand, and how big their words are: every label whole, with no word broken in the
/// middle. A label may be one word of 24 letters.
struct StageKeyGrid: Equatable {
    /// Indices into the keys, row by row.
    var rows: [[Int]]
    var size: CGFloat
    /// Low keys, one line each.
    var isLow = false

    /// How much height the keys may take.
    enum Height {
        /// As much as reads well: beside the terminal.
        case free
        /// Little: the plan above them needs it more.
        case low
        /// One row, or two low ones: the folded stage, whose height is fixed.
        case strip
    }

    static let spacing = 12.0, inset = 14.0
    private static let largest = 16.0, smallest = 10.0
    /// Below this, keys beside each other are harder to read than keys on top of each other.
    private static let comfortable = 13.0

    /// The keys of a reply. A note longer than an agent's is a sentence of Flight Deck's own, and gets a line.
    static func fit(_ keys: [GuideKey], width: CGFloat, scale: CGFloat = 1, height: Height = .free) -> StageKeyGrid {
        let labels = keys.map(\.label), grid = fit(labels, width: width, scale: scale, height: height)
        guard height == .free, keys.contains(where: { ($0.note?.count ?? 0) > StageRules.maxNote }) else { return grid }
        return StageKeyGrid(rows: labels.indices.map { [$0] }, size: grid.size)
    }

    static func fit(_ labels: [String], width: CGFloat, scale: CGFloat = 1, height: Height = .free) -> StageKeyGrid {
        guard !labels.isEmpty else { return StageKeyGrid(rows: [], size: largest * scale) }
        let all = Array(labels.indices)
        // Three: the first one, which the agent expects, gets the width.
        let paired: [[Int]] = switch labels.count {
        case 1: [[0]]
        case 2: [[0, 1]]
        case 3: [[0], [1, 2]]
        default: [[0, 1], [2, 3]]
        }
        func grid(_ rows: [[Int]], lines: Int, from largest: CGFloat = largest) -> StageKeyGrid {
            let size = rows.flatMap { row in
                let room = (width - spacing * CGFloat(row.count - 1)) / CGFloat(row.count) - inset * 2
                return row.map { StageWords.size(labels[$0], in: room, lines: lines, from: largest * scale, to: smallest) }
            }.min() ?? largest * scale
            return StageKeyGrid(rows: rows, size: size, isLow: lines == 1)
        }
        let side = grid(paired, lines: 2), stacked = all.map { [$0] }
        guard height != .free else { return side.size >= comfortable * scale ? side : grid(stacked, lines: 2) }
        let row = grid([all], lines: 2)
        if row.size >= comfortable * scale { return row }
        let low = grid(paired, lines: 1, from: 14)
        return height == .strip || low.size > smallest ? low : grid(stacked, lines: 1, from: 14)
    }
}

/// Measures words in the console's heavy face.
enum StageWords {
    /// The largest size at which `text` stands on `lines` lines with every word whole.
    static func size(_ text: String, in room: CGFloat, lines: Int, weight: NSFont.Weight = .heavy, from largest: CGFloat, to smallest: CGFloat) -> CGFloat {
        var size = largest
        while size > smallest, !fits(text, NSFont.systemFont(ofSize: size, weight: weight, width: .expanded), room, lines) { size -= 0.5 }
        return size
    }

    private static func fits(_ text: String, _ font: NSFont, _ room: CGFloat, _ lines: Int) -> Bool {
        func width(_ text: String) -> CGFloat { ceil((text as NSString).size(withAttributes: [.font: font]).width) }
        // Filled the way a label wraps, word by word. A point to spare, as SwiftUI rounds its own way.
        var used = 1, line = ""
        for word in text.split(separator: " ").map(String.init) {
            guard width(word) <= room - 1 else { return false }
            let longer = line.isEmpty ? word : line + " " + word
            if width(longer) <= room - 1 { line = longer } else { used += 1; line = word }
        }
        return used <= lines
    }
}

// MARK: - The keyboard

/// One thing on the stage the keyboard can be on.
enum StageItem: Hashable {
    case toPlan, reload, page, openOutside, closeDocument, stop, addFiles, showFiles, cancelFiles, dismissFiles, undoFile, more, approve, keepOld, key(Int), read, hide
}

/// Where the keyboard is. The stage keeps its own order, as the brief card does: AppKit's leaves out
/// buttons unless "Keyboard navigation" is on, and a person who asked for the keyboard here needs them.
enum StageCursor {
    static func moved(from item: StageItem?, by step: Int, in items: [StageItem]) -> StageItem? {
        guard !items.isEmpty else { return nil }
        guard let item, let at = items.firstIndex(of: item) else { return step > 0 ? items.first : items.last }
        return items[(at + step + items.count) % items.count]
    }

    /// Where the keyboard lands first: on what is being asked.
    static func entry(in items: [StageItem]) -> StageItem? {
        items.first { $0 == .approve || $0 == .read } ?? items.first { if case .key = $0 { true } else { false } } ?? items.first
    }
}
