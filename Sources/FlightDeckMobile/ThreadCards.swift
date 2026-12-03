import FleetKit
import SwiftUI

// The pieces of the ask thread's screen, as cards on a grouped background with an even 12 pt
// between them. Values in, views out: what is shown and when is `ThreadLive.swift`'s and
// `ThreadPageModel`'s, so none of it is decided here.

/// The card every block of the thread sits on.
private struct ThreadCardBackground: ViewModifier {
    func body(content: Content) -> some View {
        content
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(.secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: 14, style: .continuous))
    }
}

extension View {
    func threadCard() -> some View { modifier(ThreadCardBackground()) }
}

/// The question, the passage it is about, and who asked when: the thread's first card.
struct ThreadTopCard<ShowInPlan: View>: View {
    let question: String
    let anchor: WireThreadAnchor?
    let askedAt: Date?
    let status: String
    let readsFilesOnly: Bool
    /// "Show in plan ›" when the anchor names a block the reader can open.
    @ViewBuilder let showInPlan: () -> ShowInPlan

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text(question)
                .font(.title3.weight(.semibold))
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
            if let quote = anchor?.quote {
                HStack(alignment: .top, spacing: 10) {
                    Capsule().fill(Color.accentColor).frame(width: 3)
                    Text("“\(quote)”").font(.subheadline).italic().foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            HStack(alignment: .firstTextBaseline) {
                Text(ThreadAskedLine.words(anchor: anchor, at: askedAt)).font(.caption).foregroundStyle(.secondary)
                Spacer(minLength: 8)
                showInPlan()
            }
            // Answering has its own pill on the answer's card: one status, not two.
            if status != "answering", status != "open" {
                Text(ThreadStyle.statusWords(status)).font(.caption.weight(.semibold)).foregroundStyle(ThreadStyle.statusTone(status))
            }
            // As the Mac's header says it: this agent answers from the files alone, no `git log`.
            if readsFilesOnly { Text("reads files only").font(.caption).foregroundStyle(.secondary) }
        }
        .threadCard()
        .accessibilityElement(children: .contain)
    }
}

/// A message of the person's: right-aligned, blue, with its time under it.
struct ThreadBubble: View {
    let text: String
    let time: Date?
    /// Waiting behind the running turn.
    var queued = false

    var body: some View {
        VStack(alignment: .trailing, spacing: 4) {
            Text(text)
                .font(.body)
                .foregroundStyle(.white)
                .padding(.horizontal, 14).padding(.vertical, 10)
                .background(Color.accentColor, in: RoundedRectangle(cornerRadius: 18, style: .continuous))
                .textSelection(.enabled)
            if let caption = Self.caption(queued: queued, time: time) {
                Text(caption).font(.caption2).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.leading, 48)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Self.spoken(text: text, queued: queued, time: time))
    }

    /// The small line under the bubble: `Queued · 15:58`.
    static func caption(queued: Bool, time: Date?) -> String? {
        let parts = [queued ? "Queued" : nil, time.map(ThreadClock.timeOfDay)].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// What VoiceOver says: the message and its caption, so a queued message is not read as sent.
    static func spoken(text: String, queued: Bool, time: Date?) -> String {
        ["You: \(text)", caption(queued: queued, time: time)].compactMap { $0 }.joined(separator: ", ")
    }
}

/// The agent's small round mark: its initial, so one avatar does for every agent without a logo per CLI.
struct ThreadAvatar: View {
    let name: String
    var body: some View {
        Text(String(name.first ?? "A").uppercased())
            .font(.caption.weight(.bold))
            .foregroundStyle(.white)
            .frame(width: 24, height: 24)
            .background(Color.indigo, in: Circle())
            .accessibilityHidden(true)
    }
}

/// An agent's header row: avatar and name, then whatever trails (a time, the answering pill).
struct ThreadAgentHeader<Trailing: View>: View {
    let name: String
    @ViewBuilder let trailing: () -> Trailing

    var body: some View {
        // A pill that does not fit beside the name (the amber "No word from your Mac for 2 m", a
        // large type size) drops under it instead of wrapping inside itself.
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 8) {
                mark
                Spacer(minLength: 8)
                trailing().fixedSize(horizontal: true, vertical: false)
            }
            VStack(alignment: .leading, spacing: 8) {
                mark
                trailing()
            }
        }
    }

    private var mark: some View {
        HStack(spacing: 8) {
            ThreadAvatar(name: name)
            Text(name).font(.subheadline.weight(.semibold)).lineLimit(1)
        }
    }
}

/// A dot that breathes while the agent works; still under Reduce Motion. Sits just above the text
/// baseline it is aligned with, so it reads as centred on the line's x-height.
struct PulsingDot: View {
    let color: Color
    var pulsing = true
    var size: CGFloat = 8
    @State private var dimmed = false
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        Circle().fill(color).frame(width: size, height: size)
            .opacity(dimmed ? 0.3 : 1)
            .alignmentGuide(.firstTextBaseline) { $0.height + 1 }
            .onAppear {
                guard pulsing, !reduceMotion else { return }
                withAnimation(.easeInOut(duration: 0.9).repeatForever(autoreverses: true)) { dimmed = true }
            }
            .accessibilityHidden(true)
    }
}

/// The one status of a turn: a tinted pill.
struct ThreadPill: View {
    enum Tone { case working, silent, stopped }
    let words: String
    let tone: Tone

    private var tint: Color {
        switch tone {
        case .working: .accentColor
        case .silent: .orange
        case .stopped: .secondary
        }
    }

    var body: some View {
        HStack(spacing: 6) {
            switch tone {
            case .working: PulsingDot(color: tint, size: 7)
            case .silent: PulsingDot(color: tint, pulsing: false, size: 7)
            case .stopped: Image(systemName: "stop.fill").font(.system(size: 8, weight: .bold)).foregroundStyle(tint).accessibilityHidden(true)
            }
            Text(words).font(.footnote.weight(.semibold).monospacedDigit()).foregroundStyle(tint)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.horizontal, 10).padding(.vertical, 5)
        .background(tint.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("thread-status")
    }
}

/// A turn's step list: done steps with a green tick, the one in progress last with a dot.
struct ThreadStepList: View {
    let steps: [WireThreadStep]
    /// A running turn's last step is live; a stopped one's list is only what it finished.
    var live = true

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            ForEach(Array(steps.enumerated()), id: \.offset) { _, step in
                HStack(alignment: .firstTextBaseline, spacing: 8) {
                    if step.done {
                        Image(systemName: "checkmark").font(.caption.weight(.bold)).foregroundStyle(.green)
                            .frame(width: 14).accessibilityHidden(true)
                        Text(step.label).font(.subheadline).foregroundStyle(.primary)
                    } else {
                        PulsingDot(color: .accentColor, pulsing: live, size: 7).frame(width: 14)
                        Text(step.label).font(.subheadline).foregroundStyle(.secondary)
                            .opacity(live ? 1 : 0.8)
                    }
                    Spacer(minLength: 0)
                }
                .accessibilityElement(children: .combine)
                .accessibilityLabel(step.done ? "Done: \(step.label)" : "In progress: \(step.label)")
            }
        }
    }
}

/// Stop: a filled red circle with a white square, in the running card's lower-right corner. About
/// 34 pt to look at, 44 pt to hit. Pressing it sends at once (no confirmation) and the button
/// shows a spinner and "Stopping…" until the Mac reports the turn over.
struct ThreadStopButton: View {
    let state: ThreadStopState
    let action: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            if state == .stopping {
                Text("Stopping…").font(.footnote).foregroundStyle(.secondary)
            }
            Button(action: action) {
                ZStack {
                    Circle().fill(state == .stopping ? Color.red.opacity(0.7) : Color.red)
                    if state == .stopping {
                        ProgressView().controlSize(.small).tint(.white)
                    } else {
                        RoundedRectangle(cornerRadius: 2.5, style: .continuous).fill(.white).frame(width: 12, height: 12)
                    }
                }
                .frame(width: 34, height: 34)
                .frame(width: 44, height: 44)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(state != .ready)
            .accessibilityLabel(state == .stopping ? "Stopping" : "Stop answering")
        }
    }
}
