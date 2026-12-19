import FleetKit
import SwiftUI

/// A closed row's counts: unread, working, needs you, each absent at zero, in the marks the hidden
/// rows use themselves. Never a `Button`, for `ProjectHeaderRow`'s reason: it would take the
/// mouse-down `List`'s drag needs.
struct ProjectTallyView: View {
    let tally: ProjectTally
    /// Hover text; the counts in words unless the row has more to say.
    var help: String? = nil
    /// A click on the needs-you badge.
    var onNeedsYou: (() -> Void)? = nil

    var body: some View {
        HStack(spacing: 7) {
            if tally.unread > 0 {
                count(tally.unread) {
                    Circle().fill(Color.accentColor).frame(width: 7, height: 7)
                }
            }
            if tally.working > 0 {
                count(tally.working) {
                    ProgressView().progressViewStyle(.circular).controlSize(.mini)
                }
            }
            if let symbol = tally.needsYouSymbol {
                HStack(spacing: 2) {
                    Image(systemName: symbol).imageScale(.small)
                    Text("\(tally.needsYou)").font(.caption2.weight(.semibold)).monospacedDigit()
                }
                .foregroundStyle(.orange)
                .padding(.horizontal, 4)
                .padding(.vertical, 1)
                .background(Capsule().fill(Color.orange.opacity(0.22)))
                .contentShape(Rectangle())
                .modifier(Tap(action: onNeedsYou))
            }
        }
        // The name gives way, never a count: a cut numeral is a wrong number.
        .fixedSize()
        .help(help ?? tally.words.joined(separator: "\n"))
        // The row's own label says it in words.
        .accessibilityHidden(true)
    }

    private func count(_ n: Int, @ViewBuilder mark: () -> some View) -> some View {
        HStack(spacing: 3) {
            mark()
            Text("\(n)").font(.caption).monospacedDigit().foregroundStyle(.secondary)
        }
    }

    /// No recognizer at all without an action, so the press stays the row's.
    private struct Tap: ViewModifier {
        let action: (() -> Void)?
        func body(content: Content) -> some View {
            if let action { content.onTapGesture(perform: action) } else { content }
        }
    }
}
