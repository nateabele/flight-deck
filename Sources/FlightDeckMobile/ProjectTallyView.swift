import FleetKit
import SwiftUI

/// A closed row's counts: unread, working, needs you, each absent at zero. The Mac's sidebar draws
/// the same `ProjectTally` the same way, so a project reads alike on both. Its row speaks for it
/// (`ProjectTally.words`).
struct ProjectTallyView: View {
    let tally: ProjectTally

    var body: some View {
        HStack(spacing: 10) {
            if tally.unread > 0 {
                count(tally.unread) { Circle().fill(Color.accentColor).frame(width: 8, height: 8) }
            }
            if tally.working > 0 {
                count(tally.working) { ProgressView().controlSize(.mini) }
            }
            if let symbol = tally.needsYouSymbol {
                NeedsYouBadge(symbol: symbol, count: tally.needsYou)
            }
        }
        // The name gives way, never a count: a cut numeral is a wrong number.
        .fixedSize()
    }

    private func count(_ n: Int, @ViewBuilder mark: () -> some View) -> some View {
        HStack(spacing: 4) {
            mark()
            Text("\(n)").font(.caption.monospacedDigit()).foregroundStyle(.secondary)
        }
    }
}

/// The orange capsule that means "waits on you", on a project's header open or closed.
struct NeedsYouBadge: View {
    let symbol: String
    let count: Int

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: symbol)
            Text("\(count)").monospacedDigit()
        }
        .font(.caption.weight(.bold))
        .foregroundStyle(.orange)
        .padding(.horizontal, 7).padding(.vertical, 2)
        .background(Capsule().fill(Color.orange.opacity(0.22)))
    }
}
