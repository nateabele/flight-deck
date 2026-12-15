import FleetKit
import MarkdownUI
import SwiftUI
import UIKit

/// One entry in a conversation, as a row.
///
/// **Not a list of monospaced strings, and not chat bubbles either.** The first draft of this
/// screen was a `List` of near-raw text with a tool's pretty-printed JSON input dumped into a
/// row, and it was rejected on sight. What replaced it was chosen by rendering three whole
/// screens offscreen and looking at them (see docs/MOBILE.md): a dense terminal transcript, a
/// chat thread, and this — a structured feed where every entry has a named, tinted header and
/// its body is typeset for what it *is*.
///
/// The two things the renders settled, neither of which was visible in the code:
///
/// - **Monospace is for machine text only.** A long assistant message set in monospace at body
///   size fits about 38 characters to the line on a 393pt phone and turns into a grey wall.
///   Prose is set in the system font here; the terminal idiom (spec §7) is kept where it
///   carries meaning — commands, output, diffs — where column alignment is the whole point.
/// - **A call and its result belong in one card.** Rendered as two sibling rows they read as
///   two unrelated events, and a `⎿` marker did not join them across a row separator. Folded
///   into one card, a command and what it printed are one thing on screen, which is what they
///   are. `TimelineRender.entries(from:)` does the folding, on `callID` and never on
///   position.
///
/// **A MACHINE body is rendered, never parsed — in the ROW.** A body is cut at the per-item
/// byte cap wherever that lands (mid-object, mid-string, mid-escape), so a truncated tool
/// input is not parseable JSON by design, and a row that depended on decoding one would show
/// nothing for exactly the largest inputs. `TimelineStyle.commandLine` reads *lines* for that
/// reason.
///
/// The detail screen one tap away does parse, because there it can afford to fail: it draws a
/// tree when the whole body decodes and the same plain text as this row when it does not.
/// That is a screen with room for both; a three-line card is not.
///
/// Prose is the exception, and only prose: `.assistantText`, `.userTurn` and a message from
/// another agent session are drawn as the Markdown they were written in, because half of every real assistant message carries inline
/// code and one in seven a heading, a list or a fence that reads as literal syntax without a
/// parser. `TimelineStyle.rendersMarkdown` is the whole of that boundary, and its `false` arm
/// is why it is a function and not an `if`.
struct TimelineRow: View {
    let item: TimelineItem
    /// The `.toolResult` that answers `item`, folded into this row. Nil for a prose kind, for
    /// a call still running, and for a call whose result fell the other side of a page.
    var result: TimelineItem?
    /// The agent that wrote this, so its prose is headed with its name. Nil where the fleet
    /// no longer lists the session.
    var agent: String?
    /// Whether this row is currently drawing the whole of a message the ceiling cut.
    ///
    /// **Passed in, never `@State` here.** The set of open rows lives on the screen
    /// (`SessionTimelineScreen.Expansion`), and this row is a pure function of the flag it is
    /// handed — so nothing a `List` does to its cells can reach it, and the whole decision is
    /// drivable by a test with no window.
    ///
    /// The obvious alternative was a `@State` here, on the argument that a lazy `List` throws
    /// rows away and rebuilds them. That argument turns out to be **false on this SwiftUI**, and
    /// it was measured rather than assumed: `ProseExpansionRecyclingTests` scrolls a row six
    /// thousand points off screen and back at 30, 200 and 600 rows, and a probe row's own
    /// `@State` comes back intact every time — the cell is recycled, the state box is not. So
    /// this is not a rescue; it is a row that cannot be wrong about something it does not own.
    var isExpanded: Bool = false
    /// What More and Less do. `SessionTimelineScreen` is the only caller on the screen and it
    /// always passes one; it is optional so a row can be built with no screen behind it at all,
    /// which is what the offscreen harnesses and the filler rows in the tests do.
    var toggleExpanded: (() -> Void)?
    /// Where Reply sends a highlighted passage. Optional for the same reason
    /// `toggleExpanded` is: a row built with no screen behind it — the offscreen render
    /// harnesses, the filler rows in the tests — has no composer to quote into, and prose that
    /// is selectable-but-unrepliable is the correct behaviour there rather than a crash.
    var onReply: ((String) -> Void)?
    /// The screen's shared segment memo, and the width the row laid out at. Optional so a row
    /// built with no screen behind it — the offscreen harnesses, the filler rows in tests —
    /// segments directly through `TimelineStyle` as it always has.
    var segmentCache: TimelineSegmentCache?
    var widthBucket: Int = 0
    /// The screen's shared link memo for the plain-text kinds, the `TimelineLinkCache`
    /// counterpart to `segmentCache` above. Optional for the same reason: a row built with no
    /// screen behind it — the offscreen harnesses, the filler rows in tests — detects links
    /// directly through `TimelineStyle` as it always has.
    var linkCache: TimelineLinkCache?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            header
            content
            chips
        }
        // A peer message is drawn collapsed and a step back from the conversation until it is
        // opened (`TimelineStyle.peerCollapsedLines`). One opacity over the whole row, so the
        // heading and the preview recede together and come back together.
        .opacity(isCollapsedPeer ? TimelineStyle.collapsedPeerOpacity : 1)
        .padding(.vertical, 2)
        // One stop per row, one sentence. Combining would read a symbol, a heading, a chip and
        // two monospaced panels as five stops on a list hundreds of rows long.
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(
            TimelineStyle.accessibilityLabel(for: item, result: result, agent: agent)
        )
        // Copy, for a reader who cannot see the text to select it — applied AFTER the label,
        // so VoiceOver hangs the action off the one element this row combines into rather than
        // off a child it ignores. **An accessibility action, not a `.contextMenu`:** a context
        // menu is what lifted the whole row out of the list on a long press, which is the
        // press that now selects text. A sighted reader gets the same whole-message copy as
        // Copy Message in the edit menu of any selection. Only on a row with no detail screen,
        // which has a Copy of its own: `rowCopyText(for:)` is that boundary.
        .modifier(CopyAccessibilityAction(text: TimelineStyle.rowCopyText(for: item)))
        // And the same for More: the row combines its children away, so the button below is
        // not reachable by touch exploration at all and the only way to offer it is an action
        // on the combined element. Named for what the next tap DOES, like the button is.
        .modifier(ExpandAction(name: expandActionName, action: toggleExpanded))
    }

    /// `nil` on every row with nothing cut, which is the same question the link asks.
    private var expandActionName: String? {
        guard expandsInPlace else { return nil }
        return isExpanded ? "Show less" : "Show more"
    }

    /// The row's own read of `TimelineStyle.expandsInPlace(_:)` — same predicate, reusing the
    /// cache instead of asking the segmenter again.
    ///
    /// **Deliberately asks for the collapsed clamp, not `clamped` (which tracks `isExpanded`).**
    /// `TimelineStyle.expandsInPlace(_:)` calls `clampedProse(for: item)` with its default
    /// `expanded: false` — always the collapsed form — which is what makes the link
    /// "independent of the expansion state" (see that function's own doc comment): an expanded
    /// row's `clampedProse(for: item, expanded: true)` always answers `hasMore: false` by
    /// construction (`TimelineStyle.clampedProse`'s guard only reaches the clamp when
    /// `!expanded`), so reusing `clamped` here would make the Less link vanish the moment a row
    /// expands. Asking collapsed regardless of `isExpanded` is what keeps More, then Less, both
    /// drawable at the same cut.
    private var expandsInPlace: Bool {
        TimelineStyle.rendersMarkdown(item) && collapsedClamped.hasMore
    }

    /// The clamp evaluated as collapsed, whatever `isExpanded` actually is — see
    /// `expandsInPlace`, its only caller.
    private var collapsedClamped: TimelineSegmenter.Clamped {
        if let segmentCache {
            return segmentCache.clamped(for: item, expanded: false, widthBucket: widthBucket)
        }
        return TimelineStyle.clampedProse(for: item, expanded: false)
    }

    // MARK: Header

    /// Symbol, name, and the time it happened. This is the line that makes the screen
    /// scannable: the renders showed that without it every row's first line is content, and a
    /// screenful of content with no labels is exactly the "text and raw JSON" that was
    /// rejected.
    private var header: some View {
        HStack(spacing: 6) {
            // Leading, where a disclosure chevron sits everywhere else in iOS and where the eye
            // starts the line, rather than past the time on the far edge.
            if peerChevron { peerChevronButton }
            Image(systemName: TimelineStyle.symbol(for: item))
                .font(.caption2)
                .foregroundStyle(TimelineStyle.tint(for: item))
                // Fixed, so the headings line up down the list whatever symbol is beside
                // them — the same problem, and the same fix, as `SessionStatusGlyph.glyph`.
                .frame(width: 16, alignment: .center)
            Text(TimelineStyle.heading(for: item, agent: agent))
                // Every `Text` names its own font. `List { … }.font(…)` does not reach row
                // content — some rows inherited it and their neighbours did not, in the same
                // list, which is what sent `FleetListScreen` back from testing.
                .font(.caption.weight(.semibold))
                .foregroundStyle(headingColor)
            if isFailed { errorChip }
            Spacer(minLength: 8)
            // The approved layout for a task notification puts its outcome here, on the
            // heading row's trailing edge — a reader scanning a column of these looks down one
            // edge for "did it work?", and a status indented under each summary is not on it.
            if let status = TimelineStyle.taskNotification(for: item)?.status, !status.isEmpty {
                TaskNotificationStatus(status: status)
            }
            if let time = TimelineStyle.time(item.at) {
                Text(time)
                    .font(.caption2.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
        }
        // The whole heading line opens a peer message, not only the chevron: the chevron is a
        // caption-sized glyph, and the line it sits on is the target a thumb will actually hit.
        // Attached only to such a row: on a tool row the same gesture would swallow the tap
        // that opens its detail screen.
        .modifier(HeaderTap(action: peerChevron ? toggleExpanded : nil))
    }

    /// A peer message opens from its header, where a reader scanning a column of collapsed
    /// rows looks, rather than from a More link under a three-line preview.
    private var peerChevron: Bool {
        TimelineStyle.isPeerMessage(item) && expandsInPlace
    }

    /// Collapsed and dimmed. A peer message short enough to show whole has nothing to open,
    /// so it is not dimmed either: it is already everything it will ever be.
    private var isCollapsedPeer: Bool { peerChevron && !isExpanded }

    private var peerChevronButton: some View {
        Button {
            toggleExpanded?()
        } label: {
            Image(systemName: "chevron.right")
                .font(.caption2.weight(.semibold))
                .foregroundStyle(.secondary)
                .rotationEffect(.degrees(isExpanded ? 90 : 0))
                .frame(width: 16, height: 16)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// `.primary` for an agent's own prose rather than its tint, because that heading sits
    /// above the text a reader is actually here for and a coloured name pulls the eye off it.
    private var headingColor: Color {
        item.kind == .assistantText ? .primary : TimelineStyle.tint(for: item)
    }

    private var isFailed: Bool { item.body.isError || result?.body.isError == true }

    private var errorChip: some View {
        Text("Error")
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.red)
            .padding(.horizontal, 6)
            .padding(.vertical, 1)
            .background(Color.red.opacity(0.12), in: Capsule())
    }

    // MARK: Content

    @ViewBuilder
    private var content: some View {
        switch item.kind {
        case .toolCall, .toolResult:
            toolCard
        case .prompt:
            // A question the agent asked, rebuilt from the input the mapper carried. The
            // answer, when the feed holds one, is already folded in as `result` by
            // `entries(from:)` on `callID` — unchanged, because the RESULT is still a
            // `.toolResult`.
            HistoricalPromptBody(item: item)
        case .systemNotice where TimelineStyle.isCommand(item):
            commandBody
        default:
            prose
        }
    }

    /// A slash command, as the line that was typed, in the panel a user's own turn gets: the
    /// reader ran it, and a column of `/rename` and `/compact` rows is the same kind of
    /// landmark their messages are. Monospaced because a command is machine text (see
    /// `TimelineRow`'s rule). Its output, when `TimelineRender` folded one in, sits under it in
    /// the panel, secondary: what the command answered, not something anyone said.
    private var commandBody: some View {
        VStack(alignment: .leading, spacing: 6) {
            SelectableProseView(
                plain: TimelineStyle.selectableCommandLine(item.body.text),
                style: PlainTextStyle(.callout, monospaced: true),
                actions: selectionActions
            )
            if let result, !result.body.text.isEmpty {
                SelectableProseView(
                    plain: linkedText(for: result),
                    style: PlainTextStyle(.footnote, monospaced: true, color: .secondaryLabel),
                    actions: selectionActions
                )
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .multilineTextAlignment(.leading)
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        )
    }

    /// Prose, in the system font, at the size its kind deserves.
    ///
    /// A user's own turn gets a tinted panel — it is the only kind a reader writes, and in a
    /// long transcript those are the landmarks they scroll to find. That is the one idea taken
    /// from the chat-thread render; the bubble, the tail and the right alignment are not, since
    /// they cost half the width of every line and this screen holds command output.
    @ViewBuilder
    private var prose: some View {
        if !item.body.text.isEmpty {
            proseBody
                .frame(maxWidth: .infinity, alignment: .leading)
                .multilineTextAlignment(.leading)
                .padding(item.kind == .userTurn ? 10 : 0)
                .background(userTurnBackground)
        }
    }

    /// Markdown for the two kinds a human wrote (`TimelineStyle.rendersMarkdown`), plain text
    /// for the rest — and **whole or clamped on one decision**, `TimelineStyle.proseLineLimit`,
    /// which answers `nil` for a body drawn in full.
    ///
    /// An answer is read here now, in the conversation it belongs to, rather than one tap away
    /// from it. What still clamps, and why, is that function's own comment; what matters on
    /// this side is that the *same* `nil` also decides the More link
    /// (`TimelineStyle.expandsInPlace`), so a cut body always has a way to the rest of itself
    /// and an uncut one never offers one. `isExpanded` is the reader's answer to that link, and
    /// it reaches the clamp and nothing else — the row is otherwise identical in both states.
    ///
    /// The two sides are bounded differently, and they have to be: `.lineLimit` does not reach a
    /// `Markdown` view usefully. It is a `VStack` of blocks, so a limit lands on each paragraph
    /// *separately* — fourteen lines per paragraph is not a bound at all — and a heading or a
    /// table has no line count to limit. So the Markdown side is handed a shorter **document**
    /// (`TimelineStyle.proseText`), counted in the very same lines the plain side passes to
    /// `.lineLimit`.
    ///
    /// It used to be bounded by height instead — `maxHeight: 23 × 120`, clipped — and that is
    /// the defect the renders for this change found: a height and a line count are two different
    /// measurements of the same number, they disagree by about a tenth, and a real answer that
    /// measured 2,770.67pt in *both* states drew a More link that did nothing. That story is on
    /// `TimelineStyle.proseText`.
    @ViewBuilder
    private var proseBody: some View {
        // **Recognised by CONTENT, where every other branch here gates on KIND.** That is the
        // load-bearing part, not this branch's position: `rendersMarkdown` is a switch over
        // kinds, so teaching it `.systemNotice` wholesale would push a `system-reminder`'s
        // ordinary prose through the markdown parser as well — it admits exactly one notice, a
        // peer session's message, by name. `parse` answers nil for every notice that is not a
        // run of fields, so each of those falls through below exactly as it always did. (Order
        // is not what saves us — `rendersMarkdown` is false for a `task-notification` — but
        // reading the specific case first is how this stays legible.)
        if let notification = TimelineStyle.taskNotification(for: item) {
            TaskNotificationBody(notification: notification, expanded: isExpanded, onReply: onReply)
                .foregroundStyle(proseColor)
        } else if TimelineStyle.rendersMarkdown(item) {
            // `spacing: 0`, and it is load-bearing rather than tidy. A single `Markdown`
            // document spaces its own blocks through `markdownMargin` — `.em(0.7)` under a
            // fenced block, and so on — and those margins survive the split into one view per
            // segment. Any `VStack` spacing on top of them would be added between blocks that
            // already have their gap, so a segmented body would drift apart from the same
            // message rendered whole.
            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(segments.enumerated()), id: \.offset) { _, segment in
                    TimelineSegmentView(
                        segment: segment, onReply: onReply,
                        messageText: TimelineStyle.rowCopyText(for: item)
                    )
                }
            }
            .font(proseFont)
            .foregroundStyle(proseColor)
        } else {
            SelectableProseView(
                plain: linkedText(for: item),
                style: PlainTextStyle(
                    proseTextStyle,
                    monospaced: proseIsMonospaced,
                    italic: item.kind == .thinking,
                    color: proseColor == .secondary ? .secondaryLabel : .label,
                    maxLines: TimelineStyle.proseLineLimit(for: item, expanded: isExpanded)
                ),
                actions: selectionActions
            )
        }
    }

    /// A machine-text body's bare URLs, turned into taps — see `TimelineLinkCache` for why this
    /// goes through the screen's memo rather than `TimelineStyle.linkedPlainText` directly.
    ///
    /// **One function, two callers, one cache entry per id.** `proseBody` above asks for `item`
    /// itself; `toolCard` below asks for `output` — the paired `.toolResult`, not `item`, since
    /// `TimelineStyle.outputBody(of:result:)` is where a folded card's output actually lands.
    /// Taking the target as a parameter rather than reading `item` keeps both call sites on the
    /// one lookup instead of growing a near-duplicate for the card.
    ///
    /// Internal rather than `private`, so `TimelineLinkTests` can prove a row is actually wired
    /// to its `linkCache` without hosting a view — the same "drivable by a test with no window"
    /// reason `isExpanded`'s own doc comment gives for staying a plain argument.
    func linkedText(for target: TimelineItem) -> AttributedString {
        if let linkCache {
            return linkCache.linked(for: target)
        }
        return TimelineStyle.linkedPlainText(target.body.text)
    }

    /// The body this row draws, already cut to the ceiling if it needed cutting.
    private var segments: [TimelineSegment] {
        clamped.segments
    }

    /// The split at the row's actual `isExpanded`, cached so a re-render costs a dictionary
    /// lookup rather than another walk of the body. Routed through `segmentCache` when the
    /// screen handed one in; a row built with no screen behind it — the offscreen harnesses,
    /// the filler rows in tests — segments directly through `TimelineStyle`, exactly as it
    /// always has. (`expandsInPlace` deliberately does NOT reuse this one — see its own
    /// comment — so it has its own `collapsedClamped`, which is the same cache and often the
    /// same key when the row is collapsed.)
    private var clamped: TimelineSegmenter.Clamped {
        if let segmentCache {
            return segmentCache.clamped(for: item, expanded: isExpanded, widthBucket: widthBucket)
        }
        return TimelineStyle.clampedProse(for: item, expanded: isExpanded)
    }

    private var proseFont: Font {
        switch item.kind {
        case .thinking: return .callout
        case .unknown: return .system(.footnote, design: .monospaced)
        // A command's output standing alone — too long to fold under its command — is still
        // terminal text, columns and all.
        case .systemNotice where TimelineRender.isCommandOutput(item):
            return .system(.footnote, design: .monospaced)
        default: return .body
        }
    }

    /// `proseFont`, as the text style and face a `PlainTextStyle` names.
    private var proseTextStyle: UIFont.TextStyle {
        switch item.kind {
        case .thinking: return .callout
        case .unknown: return .footnote
        case .systemNotice where TimelineRender.isCommandOutput(item): return .footnote
        default: return .body
        }
    }

    private var proseIsMonospaced: Bool {
        item.kind == .unknown || (item.kind == .systemNotice && TimelineRender.isCommandOutput(item))
    }

    /// The edit menu's additions for any selection in this row (`TimelineSelection`).
    private var selectionActions: [ProseAction] {
        TimelineSelection.actions(onReply: onReply, messageText: TimelineStyle.rowCopyText(for: item))
    }

    private var proseColor: Color {
        item.kind == .thinking || item.kind == .unknown ? .secondary : .primary
    }

    @ViewBuilder
    private var userTurnBackground: some View {
        if item.kind == .userTurn {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.accentColor.opacity(0.10))
        }
    }

    // MARK: The tool card

    /// A command and what it printed, as one object.
    ///
    /// Monospaced, because this is the content the terminal idiom is actually *for*: a
    /// column-aligned `ls`, a diff, a stack trace. The surface is what separates it from the
    /// prose above and below it without a rule or a bubble.
    private var toolCard: some View {
        VStack(alignment: .leading, spacing: 0) {
            if item.kind == .toolCall {
                // Selectable where it sits, like every block: a long press selects, and a tap
                // with nothing selected still falls through to the row's `NavigationLink`
                // (`SelectableProseView.TextView.gestureRecognizerShouldBegin`).
                SelectableProseView(
                    plain: AttributedString(commandText),
                    style: PlainTextStyle(
                        .footnote, monospaced: true,
                        color: commandText == Self.emptyBody ? .secondaryLabel : .label,
                        maxLines: 3
                    ),
                    actions: TimelineSelection.actions(onReply: onReply, messageText: nil)
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            if let output, !output.body.text.isEmpty {
                if item.kind == .toolCall { Divider() }
                // Six lines of output is enough to recognise it and not enough to bury the
                // conversation; the row taps through to all of it.
                SelectableProseView(
                    plain: linkedText(for: output),
                    style: PlainTextStyle(
                        .caption1, monospaced: true,
                        color: output.body.isError ? .systemRed : .secondaryLabel,
                        maxLines: 6
                    ),
                    actions: TimelineSelection.actions(onReply: onReply, messageText: nil)
                )
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(isFailed ? Color.red.opacity(0.35) : Color.clear)
        )
    }

    private var output: TimelineItem? { TimelineStyle.outputBody(of: item, result: result) }

    /// The command slot's text. A tool call whose input the Mac summarized shows the summary;
    /// one it did not shows the first line of the body that carries anything. A call with
    /// neither — an input of `{}`, or a record with no body at all — says so rather than
    /// collapsing the card to a bar of empty grey.
    private var commandText: String {
        let line = TimelineStyle.commandLine(for: item)
        return line.isEmpty ? Self.emptyBody : line
    }

    private static let emptyBody = "(no input)"

    // MARK: Chips

    /// What the Mac cut, and what this row cut — said on the row, in that order.
    ///
    /// A tool result truncated at the item cap looks exactly like a short one, and a reader who
    /// does not know the output was cut will act on a partial file read as though it were
    /// whole. Both halves of a folded card are counted, since either can be the one that was
    /// cut. **They are two different shortfalls and both can be true at once**: the scissors
    /// is bytes the Mac never sent, and the second chip is words this row had no room for.
    @ViewBuilder
    private var chips: some View {
        let dropped = item.body.truncatedBytes + (result?.body.truncatedBytes ?? 0)
        if let chip = TimelineStyle.truncationChip(dropped) {
            Label(chip, systemImage: "scissors")
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        // A peer message's way out is its header chevron, so it carries no second one here.
        if expandsInPlace && !TimelineStyle.isPeerMessage(item) {
            moreLink
        }
    }

    /// The way out of the ceiling, **at the cut, because that is where the reader is.**
    ///
    /// It replaced "Read the whole message" and a push. The chevron a `List` floats at a row's
    /// vertical centre is two screenfuls above the cut on a row this tall
    /// (`ui-renders/prose-full/after/very-long-*.png` is that argument), and the screen it led
    /// to drew the identical words a second time. This is one word where the message stops, and
    /// the rest arrives under it without the conversation moving.
    ///
    /// **Both directions, one control.** A row that can open is a row that can shut again —
    /// four screenfuls of an answer a reader has finished with is four screenfuls between them
    /// and the next message — so the link says Less once it is open. The chevron points the way
    /// the content is about to move, which is the only thing that distinguishes the two states
    /// at this size.
    ///
    /// Accent-coloured rather than `.secondary` like the scissors chip beside it: that chip is
    /// a statement and this is a control, and the render is what settled it — in `.secondary`
    /// at `.caption2` it reads as a third line of footnote and nothing says it can be tapped.
    /// `.contentShape` keeps the touch target on the words: a `Button` whose label is a small
    /// word in a 2,700pt row must not claim the row.
    ///
    /// **A word, not a `Label`.** It used to carry a chevron pointing the way the content was
    /// about to move. The chevron is what made it read as a control bolted underneath the
    /// message rather than part of it — and the message is the thing this screen is for. What
    /// is left is the accent colour, which on a screen whose prose is `.primary` is enough to
    /// say it can be tapped, and the position: its own line, in the prose's own left margin,
    /// where the text it continues ended.
    ///
    /// **Both directions still, one word.** Less sits where More sat — the line after the prose
    /// — which in an opened row is four screenfuls further down, since that is where the prose
    /// now ends. What the position buys is that the way out is always in the same place
    /// *relative to the text*, which the alternative could not offer: a link trailing the cut
    /// sentence puts More mid-paragraph and Less at the very end of the message, two different
    /// shapes for one control.
    private var moreLink: some View {
        Button {
            toggleExpanded?()
        } label: {
            Text(isExpanded ? "Less" : "More")
                .font(.footnote.weight(.semibold))
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .foregroundStyle(Color.accentColor)
    }
}

/// A tap on a peer message's heading line opens or closes it; on any other row, nothing.
private struct HeaderTap: ViewModifier {
    let action: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let action {
            content.contentShape(Rectangle()).onTapGesture(perform: action)
        } else {
            content
        }
    }
}

/// More and Less, for a reader who cannot see the button.
///
/// The row combines its children away (`.accessibilityElement(children: .ignore)`), so the link
/// in `chips` is not reachable by touch exploration at all — an action on the combined element
/// is the only place it can go. Written as a modifier taking an optional name for exactly the
/// reason `CopyAccessibilityAction` is: the two arms of "does this row expand" are different view types, and
/// a `@ViewBuilder` around the whole row would erase every row in the list.
private struct ExpandAction: ViewModifier {
    /// `nil` for a row with nothing cut. Named for what the next activation does, so a listener
    /// hears "Show less" on a row that is already open.
    let name: String?
    let action: (() -> Void)?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let name, let action {
            content.accessibilityAction(named: Text(name), action)
        } else {
            content
        }
    }
}

/// One segment, drawn by whichever renderer can honour it — and **selectable where it sits,
/// whatever it is.**
///
/// A long press used to lift a code block, a list or a table out of the conversation into a
/// context menu holding one Copy. Every block is now text the reader can select in place: prose,
/// a list and a quote through `TimelineProseText`, a fence through the terminal's colours, a
/// table cell by cell. Copying the whole of a message is in the edit menu of any selection in
/// it (`messageText`), so nothing that menu offered is lost.
///
/// **Its own view rather than a method on the row, because it has two callers.**
/// `TaskNotificationBody` draws the same kinds inside an agent's report, and a second copy of
/// this switch is exactly the drift that drew a block one way in one place and another way in
/// the other.
struct TimelineSegmentView: View {
    let segment: TimelineSegment
    var onReply: ((String) -> Void)?
    /// The whole message this segment is part of, for the edit menu's Copy Message. `nil` where
    /// there is no one message to copy.
    var messageText: String?
    /// Turns the bare file paths in prose into links once the Mac confirms them. Never applied
    /// to `.code`: a path in a fenced block is part of the code, not a reference.
    @Environment(\.filePathLinking) private var fileLinks

    /// Web addresses in code spans, then confirmed file paths, written in as links.
    private func linked(_ markdown: String) -> String {
        let urls = URLLinkDetection.linkingCodeSpans(markdown)
        return fileLinks?.linking(urls) ?? urls
    }

    private var actions: [ProseAction] {
        TimelineSelection.actions(onReply: onReply, messageText: messageText)
    }

    @ViewBuilder
    var body: some View {
        switch segment {
        case .prose(let raw):
            let text = linked(raw)
            if onReply != nil {
                SelectableProseView(markdown: text, actions: actions)
            } else {
                // No screen behind this row. MarkdownUI draws it, which is also the renderer
                // the offscreen harnesses have always compared against.
                Markdown(text)
                    .markdownTheme(TimelineMarkdown.theme)
            }
        case .code(let language, let text):
            TimelineCodeBlock(code: text, language: language, actions: actions)
        case .richBlock(let text):
            TimelineRichBlock(text: linked(text), actions: actions)
        case .visual(_, let caption):
            // The transcript never opens the visuals gate, so none arrives; if one ever did, its
            // caption is the honest thing to show.
            Text(caption).font(.callout).foregroundStyle(.secondary)
        case .arch(let body):
            // Likewise: only the plan reader opens the architecture gate. The honest fallback is the code block.
            TimelineCodeBlock(code: body, language: "fd-arch", actions: actions)
        case .diagram(let diagram):
            // Likewise: only the plan reader opens the diagrams gate.
            TimelineCodeBlock(code: diagram.source, language: diagram.language.rawValue, actions: actions)
        }
    }
}

/// What a selection's edit menu adds in the timeline, in one place so every block offers the
/// same two: Reply (quote it into the composer) and Copy Message (the whole message, which is
/// what a long press on the row used to put on the clipboard).
enum TimelineSelection {
    static func actions(onReply: ((String) -> Void)?, messageText: String?) -> [ProseAction] {
        var actions: [ProseAction] = []
        if let onReply {
            actions.append(ProseAction(title: "Reply", systemImage: "arrowshape.turn.up.left", perform: onReply))
        }
        if let messageText, !messageText.isEmpty {
            actions.append(ProseAction(title: "Copy Message", systemImage: "doc.on.doc") { _ in
                // `UIPasteboard` directly: the message on the clipboard in one gesture, not a
                // share sheet to dismiss afterwards.
                UIPasteboard.general.string = messageText
            })
        }
        return actions
    }
}

/// A fenced block: the theme's terminal panel, with the code selectable inside it.
///
/// The panel is `TimelineMarkdown.theme`'s `codeBlock` drawn in SwiftUI — the same 10pt padding,
/// continuous 10pt corner, terminal background and hairline — and the text is
/// `SelectableText.code`, the same highlighter in the same palette. Long lines wrap, as they did.
struct TimelineCodeBlock: View {
    let code: String
    let language: String?
    var actions: [ProseAction] = []
    /// The theme's `markdownMargin(bottom: .em(0.7))`, which the block carried as a `Markdown`.
    @ScaledMetric(relativeTo: .body) private var gap: CGFloat = 17 * 0.7

    var body: some View {
        SelectableProseView(code: Self.trimmed(code), language: language, actions: actions)
            .padding(10)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(TerminalPalette.background)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(Color(.separator), lineWidth: 0.5)
            )
            .padding(.bottom, gap)
    }

    /// The terminal has no line after a block's last; a trailing newline is an empty one.
    static func trimmed(_ code: String) -> String {
        code.hasSuffix("\n") ? String(code.dropLast()) : code
    }
}

/// A table, a list or a quote, selectable.
///
/// A table keeps its grid (`PlanTableView`), each cell selectable on its own. A list is
/// `TimelineProseText`'s hanging paragraphs. A quote is the theme's leading rule beside its text,
/// which `TimelineProseText` sets in the secondary colour.
///
/// **One rich segment can hold all three.** The segmenter runs consecutive rich lines into one
/// block (a loose list must stay one list), so a list followed by a quote followed by a table
/// arrives as one string; MarkdownUI drew that whole, and here it is cut back into its parts.
struct TimelineRichBlock: View {
    let text: String
    var actions: [ProseAction] = []
    @ScaledMetric(relativeTo: .body) private var gap: CGFloat = 17 * 0.7

    enum Kind: Equatable { case table, quote, list }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(Self.parts(of: text).enumerated()), id: \.offset) { _, part in
                partView(part.kind, part.text)
                    .padding(.bottom, gap)
            }
        }
    }

    @ViewBuilder
    private func partView(_ kind: Kind, _ text: String) -> some View {
        if kind == .table, let table = PipeTable.parse(text) {
            PlanTableView(source: text, table: table, selectable: true)
        } else if kind == .quote {
            HStack(spacing: 8) {
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .fill(Color.secondary.opacity(0.4))
                    .frame(width: 3)
                SelectableProseView(markdown: text, actions: actions)
            }
            .fixedSize(horizontal: false, vertical: true)
        } else {
            SelectableProseView(markdown: text, actions: actions)
        }
    }

    /// The block cut where the kind of its starting lines changes. A line that starts nothing —
    /// a list item's lazy continuation, a blank line inside a loose list — stays with the part
    /// above it; blank lines at a part's edges are dropped.
    static func parts(of text: String) -> [(kind: Kind, text: String)] {
        var parts: [(kind: Kind, lines: [Substring])] = []
        for line in text.split(separator: "\n", omittingEmptySubsequences: false) {
            let kind = Self.kind(of: line)
            if let kind, kind != parts.last?.kind {
                parts.append((kind, [line]))
            } else if parts.isEmpty {
                parts.append((.list, [line]))
            } else {
                parts[parts.count - 1].lines.append(line)
            }
        }
        return parts.compactMap { part in
            let trimmed = part.lines.joined(separator: "\n").trimmingCharacters(in: .newlines)
            return trimmed.isEmpty ? nil : (part.kind, trimmed)
        }
    }

    /// What a line starts, or `nil` for a line that starts nothing. Indented list items are
    /// `.list` at any depth, since a nested list is still the list.
    private static func kind(of line: Substring) -> Kind? {
        let body = line.drop { $0 == " " || $0 == "\t" }
        guard let first = body.first else { return nil }
        if first == "|" { return .table }
        if first == ">" { return .quote }
        if "-*+".contains(first), body.dropFirst().first == " " { return .list }
        if first.isNumber {
            let rest = body.drop(while: \.isNumber)
            if let delimiter = rest.first, delimiter == "." || delimiter == ")", rest.dropFirst().first == " " {
                return .list
            }
        }
        return nil
    }
}

/// Copy, as an accessibility action, for the rows that have nowhere to send a reader for it.
///
/// A modifier taking an optional string for the reason `ExpandAction` is one: the two arms are
/// different view types, and a `@ViewBuilder` around the whole row would erase them on every row
/// in the list. `nil` is "this row leads somewhere that has a Copy button already", or "there is
/// nothing to copy" — `TimelineStyle.rowCopyText(for:)` decides both.
private struct CopyAccessibilityAction: ViewModifier {
    let text: String?

    @ViewBuilder
    func body(content: Content) -> some View {
        if let text {
            content.accessibilityAction(named: Text("Copy")) {
                UIPasteboard.general.string = text
            }
        } else {
            content
        }
    }
}
