import Foundation

/// What a reader has chosen on one question dialog, and which of its questions is on screen.
struct PromptDraft: Equatable {
    /// Which question is on screen.
    var page = 0
    /// The rows picked, per question. A row one past the options is the "Type something" row.
    var picks: [Int: Set<Int>] = [:]
    /// What the reader has typed into each question's "Type something" field.
    var typed: [Int: String] = [:]

    /// Record a tap. Single-select replaces, and moves on to the next question the way the
    /// terminal's dialog does when Return is pressed on a row; multiSelect toggles and stays,
    /// because the reader is not finished until they say so.
    mutating func choose(question: Int, option: Int, multiSelect: Bool, isLast: Bool) {
        guard multiSelect else {
            picks[question] = [option]
            if !isLast { page = question + 1 }
            return
        }
        picks[question, default: []].formSymmetricDifference([option])
    }
}

/// Every dialog's draft, by call id.
///
/// **Read through the call, never as one shared value that is cleared later.** The page and the
/// picks used to be the card's own state, reset by the first *tap* on a new dialog. The card
/// outlives the dialog it shows, so until that tap a new set of questions was drawn on the page
/// the last set ended on, with its dots filled in; the tap then reset the page and sent the
/// reader back to the first question. Keyed, a dialog nobody has touched reads as empty from its
/// first frame, and one that another dialog interrupts comes back where the reader left it.
struct PromptDrafts: Equatable {
    private var byCall: [String: PromptDraft] = [:]

    subscript(call: String) -> PromptDraft {
        get { byCall[call] ?? PromptDraft() }
        set { byCall[call] = newValue }
    }
}
