import FleetKit
import PhotosUI
import SwiftUI

/// The field at the foot of a session screen, and the outbox above it.
///
/// **The outbox rows sit here rather than in the `List`**, and that is the same decision
/// `PromptOutbox`'s comment argues: the list is the conversation, every row of which is a
/// record the agent has written, and a message the agent has not taken yet does not belong in
/// it. Above the field, dimmed, with its own state, it reads as what it is — something on its
/// way — rather than as something that happened.
///
/// **Nothing here is monospaced**, and that is the screen's rule rather than this view's
/// taste: monospace is reserved for machine text (see `TimelineRow`, whose renders settled
/// it), and a message a person is typing is prose — the same prose that comes back as a
/// `.userTurn` set in the system font one row above. Monospaced body text also fits about 38
/// characters to the line on a 393pt phone, which is the wall those renders rejected, and a
/// composer is the one place on the screen where a person is reading their own sentence back.
struct PromptComposer: View {
    /// Read live from the fleet by the screen above, so a session going to a shell, or
    /// closing on the Mac, disables this within a second rather than at the next push.
    let session: WireSession?
    let model: SessionTimelineModel

    /// **The draft lives on the model, not here.** Reply, on a selection in a timeline row,
    /// has to reach the box from a view that knows nothing about this one — see
    /// `SessionTimelineModel.draft`. What stayed is everything about the *field*: its focus,
    /// its deferred repaint, and when it may be sent.
    private var draft: Binding<String> {
        Binding { model.draft } set: { model.draft = $0 }
    }

    /// Bumped when a quotation arrives or a command is chosen, which puts the keyboard up, so
    /// the reader is typing into the space it just made rather than hunting for the field.
    /// Never bumped on an ordinary draft change: focusing a composer on every keystroke is how
    /// a keyboard fights the person using it.
    @State private var focusTicks = 0

    /// The `draft` parameter is gone with the `@State` it seeded; the offscreen render harness
    /// sets `model.draft` before building the composer, which is one fewer way for the two to
    /// disagree about what is in the box.
    /// `commands` seeds the list before the first load, for the render harness, which draws
    /// before a `.task` can run.
    init(session: WireSession?, model: SessionTimelineModel, onOpenAccounts: (() -> Void)? = nil,
         loadCommands: (() async -> [WireSlashCommand])? = nil, commands: [WireSlashCommand] = [],
         uploadImage: ComposerImages.Upload? = nil) {
        self.session = session
        self.model = model
        self.onOpenAccounts = onOpenAccounts
        self.loadCommands = loadCommands
        self.uploadImage = uploadImage
        _commands = State(initialValue: commands)
    }

    /// Sends an image to the Mac and answers its path there (`FleetModel.uploadImage`). Nil
    /// where there is no Mac to send to (the render harnesses), which leaves the composer
    /// without image controls.
    let uploadImage: ComposerImages.Upload?

    /// What the photo picker last chose; emptied as soon as it is read.
    @State private var pickedPhotos: [PhotosPickerItem] = []

    /// Fetches the tab's slash commands from the Mac. Nil where there is no Mac to ask (the
    /// render harnesses), which leaves the composer without completions.
    let loadCommands: (() async -> [WireSlashCommand])?

    /// The tab's slash commands, as last loaded. Loaded when the screen opens and again each
    /// time the reader starts a command, so a list from before a skill was added does not
    /// stay; `FleetModel` keeps it a minute, so that is rarely a round trip.
    @State private var commands: [WireSlashCommand] = []

    /// The rows the completion list shows for the draft as it is now.
    private var completions: [WireSlashCommand] {
        SlashCommandCompletion.matches(for: model.draft, in: commands)
    }

    /// The draft is a command still being named, the one time autocorrect has nothing to
    /// offer: it would "fix" `/reload-skills` into words.
    private var isNamingCommand: Bool { SlashCommandCompletion.query(in: model.draft) != nil }

    /// Opens the session's account sheet. A bare `/switch-account` calls this in place of a
    /// send (`SessionInfoStyle.opensAccountSheet`). Nil where there is no sheet to open.
    let onOpenAccounts: (() -> Void)?

    /// Why this tab cannot take a message right now, or `nil` when it can.
    ///
    /// **Refused here as well as on the Mac, and the two are not redundant.** The Mac's
    /// refusal is the guarantee — `SessionStore.submitPrompt` re-checks everything regardless
    /// of what a client claims — and this one is the difference between a disabled field with
    /// a sentence under it and a message someone composed, sent, and got an error for.
    ///
    /// `busy` and `waiting` are deliberately AVAILABLE. A prompt arriving mid-turn is the
    /// ordinary case — mid-turn is when a person reaches for their phone — and the Mac holds
    /// it in `promptQueue` until the input box is free. A composer that disabled itself
    /// during a turn would stop working exactly when it is most wanted.
    ///
    /// The three sentences are the same copy `SessionTimelineModel.promptMessage(for:)` gives
    /// for the wire codes the Mac answers with (`unsupported_agent`, `not_running`,
    /// `unknown_session`), because they are the same three refusals: the phone saying it early
    /// and the Mac saying it late must not be two different explanations of one fact.
    static func unavailable(for session: WireSession?) -> String? {
        guard let session else { return "This session is no longer open on your Mac." }
        // A string comparison, not an enum, for the reason `WireSession.agent` is a `String`:
        // a client-side enum would throw on an agent added after this build shipped. An
        // unrecognised agent falls here, which is right — an agent nobody has heard of has no
        // known input box either.
        //
        // claude, codex and grok are all typeable, by the same route: text into the tab's pty.
        // Neither goes through an agent API — codex's would refuse anyway, because its tab
        // holds the thread's writer lock. An agent this build has never heard of is refused
        // here, which is right: nobody knows where its input box is or what it looks like.
        //
        // opencode is typeable by a third route, its own API: the Mac sends the message to the
        // session's server (`prompt_async`), which queues it behind a running turn.
        guard session.agent == "claude" || session.agent == "codex" || session.agent == "grok"
            || session.agent == "opencode" else {
            return "Flight Deck can't type into a \(session.agent) session from here."
        }
        // `nil` is "no agent process registered" and is NOT `idle` — a statusless tab has no
        // input box. `"shell"` used to be refused alongside it on the theory that it was a
        // bare prompt; it is not, and never was: it is `idle` with a background task, which
        // is a tab at its prompt waiting for exactly this.
        // Before the activity check: mid-move the old agent's status is dropped, and "no agent
        // running" would read as something wrong rather than a few seconds' wait. The Mac
        // refuses a message then, or would type it into the agent the move is retiring.
        switch session.moving {
        case nil: break
        case WireSessionMove.account: return "Switching accounts. This tab takes messages again in a few seconds."
        case WireSessionMove.project: return "Moving to another project. This tab takes messages again in a few seconds."
        default: return "This tab is moving. It takes messages again in a few seconds."
        }
        guard session.activity != nil else {
            return "There's no agent running in this tab right now."
        }
        return nil
    }

    /// Whether the Send button does anything.
    ///
    /// `isSending` is the double-tap guard: one message in flight at a time, so a second tap
    /// before the first ack cannot become two messages in the agent's queue.
    static func canSend(draft: String, unavailable: String?, isSending: Bool) -> Bool {
        unavailable == nil && !isSending && PromptText(draft) != nil
    }

    private var unavailableReason: String? { Self.unavailable(for: session) }

    private var sendable: Bool {
        model.images.isSettled && Self.canSend(
            draft: message, unavailable: unavailableReason, isSending: model.outbox.isSending
        )
    }

    /// What Send types: the draft, then a line per image the Mac has saved.
    private var message: String {
        PromptImages.message(model.draft, paths: model.images.paths)
    }

    /// **A hairline and an opaque colour, not a `Material`, and the render is what settled
    /// it.** `.background(.bar)` was the first construction, and it failed twice: with nothing
    /// but a blur between the bar and a `.plain` list on the same colour, there was no edge at
    /// all in either theme — and a material makes SwiftUI blend `.secondary` content over it
    /// *vibrantly*, which in dark mode took the outbox row's own message text and the Send
    /// glyph down to invisible. A rule and `systemBackground` is what every composer on this
    /// phone actually is, and it is drawn from the same vocabulary as the rest of the screen,
    /// which uses explicit colours and no materials anywhere.
    var body: some View {
        VStack(spacing: 0) {
            Divider()
            VStack(alignment: .leading, spacing: 8) {
                // Only a failure gets a row here. `.sending`/`.accepted` show no cue but the
                // disabled Send button, and `.delivered` is the inline transcript ghost (see
                // `SessionTimelineScreen.ghostRow`) — a row in both places would be the same
                // fact said twice, once above the field and once in the conversation it is
                // about to join.
                ForEach(model.outbox.entries.filter { if case .failed = $0.state { true } else { false } }) { entry in
                    outboxRow(entry)
                }
                if let reason = unavailableReason {
                    unavailableNote(reason)
                } else {
                    if !completions.isEmpty { completionList }
                    if !model.images.isEmpty { imageStrip }
                    field
                }
            }
            // Matches the leading inset of every row in the list above, so the field's left
            // edge lines up with the conversation rather than sitting a few points inside it.
            .padding(.horizontal, 16)
            .padding(.vertical, 10)
        }
        .background(Color(.systemBackground))
        .task(id: session?.agent) { await reloadCommands() }
        .onChange(of: pickedPhotos) { _, items in
            guard !items.isEmpty else { return }
            pickedPhotos = []
            Task { @MainActor in
                for item in items {
                    if let data = try? await item.loadTransferable(type: Data.self) { attach(data) }
                }
            }
        }
        .onChange(of: isNamingCommand) { _, naming in
            if naming { Task { await reloadCommands() } }
        }
    }

    private func attach(_ data: Data) {
        guard let uploadImage else { return }
        model.images.add(data, upload: uploadImage)
    }

    private func reloadCommands() async {
        guard let loadCommands else { return }
        commands = await loadCommands()
    }

    // MARK: Completions

    /// The commands that match what is typed, above the field, best first.
    ///
    /// **Above the field and not over the conversation**, inside the composer's own bar, so it
    /// rises with the keyboard and never hides the message being answered behind a floating
    /// panel. Capped at `SlashCommandCompletion.maxRows`: a longer prefix narrows it faster
    /// than scrolling a list a thumb is already covering.
    private var completionList: some View {
        VStack(alignment: .leading, spacing: 0) {
            ForEach(Array(completions.enumerated()), id: \.element.id) { index, command in
                if index > 0 { Divider().padding(.leading, 12) }
                completionRow(command)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(.secondarySystemBackground))
        )
        .accessibilityElement(children: .contain)
        .accessibilityLabel("Commands")
        .accessibilityIdentifier("composer-completions")
    }

    /// One command: its name as it will be typed, and the one line that says what it does.
    /// The whole row is the target, at least 44 points tall.
    private func completionRow(_ command: WireSlashCommand) -> some View {
        Button {
            choose(command)
        } label: {
            VStack(alignment: .leading, spacing: 1) {
                Text("/" + command.name)
                    .font(.system(.callout, design: .monospaced).weight(.semibold))
                    .foregroundStyle(Color.accentColor)
                    .lineLimit(1)
                if !command.summary.isEmpty {
                    Text(command.summary)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
            .padding(.horizontal, 12)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, minHeight: 44, alignment: .leading)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(command.summary.isEmpty ? "/\(command.name)" : "/\(command.name), \(command.summary)")
        .accessibilityHint("Puts this command in the message.")
        .accessibilityIdentifier("completion-\(command.name)")
    }

    /// The command into the draft, with a space after it for its arguments, and the field
    /// keeps focus. Set twice for the reason Send clears twice.
    private func choose(_ command: WireSlashCommand) {
        let line = SlashCommandCompletion.completing(command)
        model.draft = line
        focusTicks += 1
        DispatchQueue.main.async { model.draft = line }
    }

    // MARK: The field

    private var field: some View {
        HStack(alignment: .bottom, spacing: 8) {
            if uploadImage != nil { imageControls }
            // Grows with a pasted paragraph instead of scrolling a single line the writer
            // cannot see the start of, up to six lines, so a long message does not push the
            // conversation off screen. Its Paste takes an image too: see `ComposerTextView`.
            ComposerTextView(text: draft, focusTicks: focusTicks, isNamingCommand: isNamingCommand,
                             onPasteImages: canTakeImage ? { images in images.forEach(attach) } : nil)
                // Autocorrect and sentence capitalisation are both on, like every other iOS
                // text field, because what gets typed here is prose to an agent, not a shell
                // word; both are off only while a command is being named (`isNamingCommand`).
                // `.sentences` capitalises only the first letter of a sentence, so a flag like
                // `-rf` in the middle of a message is left alone.
                .overlay(alignment: .topLeading) {
                    if model.draft.isEmpty {
                        Text("Message")
                            .font(.body)
                            .foregroundStyle(Color(.placeholderText))
                            .lineLimit(1)
                            .allowsHitTesting(false)
                            .accessibilityHidden(true)
                    }
                }
                .padding(.horizontal, 12)
                .padding(.vertical, 7)
                .background(
                    // The one surface on this bar, and it is what says "type here". The same
                    // fill the tool cards and the failure notice use, so the composer is drawn
                    // from the screen's own vocabulary rather than a second one.
                    RoundedRectangle(cornerRadius: 18, style: .continuous)
                        .fill(Color(.secondarySystemBackground))
                )
            sendButton
        }
        // A quotation has just been appended. Take focus so the keyboard is up under the space
        // the quote made — `quoteTicks` and not `model.draft`, so this fires for a Reply and
        // never for typing.
        .onChange(of: model.quoteTicks) { focusTicks += 1 }
    }

    /// The glyph, not a worded button. This is the one control on the screen with an
    /// established platform shape — every composer on this phone puts an arrow in a circle at
    /// the trailing end of the field — and the `Copy`/`Raw` construction the detail screen
    /// uses is for a caption-sized control in a panel header, which this is not.
    private var sendButton: some View {
        Button {
            if let onOpenAccounts, SessionInfoStyle.opensAccountSheet(model.draft, agent: session?.agent) {
                onOpenAccounts()
            } else {
                model.send(message)
                model.images.clear()
            }
            model.draft = ""
            // And again on the next turn of the run loop, which is not redundant.
            //
            // When the field was a `TextField(axis: .vertical)` (UITextView-backed), clearing
            // its binding in the same update cycle as the tap — while the field still held
            // focus — left the view painting the OLD text over the new, empty state. The
            // second clear is kept for `ComposerTextView`, which costs nothing. The state itself is
            // correct; only the pixels are wrong, which is a genuinely confusing bug to look
            // at because the message did send.
            //
            // How that was pinned down, since "the text does not clear" reads like the
            // opposite: the Send button goes DISABLED after the tap. `canSend` disables only
            // when the tab is unavailable, a send is in flight, or `PromptText(draft) == nil`.
            // Editing the field re-enables it, which rules out the in-flight case — so the
            // reason it was disabled is that `draft` was already empty, while the field went
            // on showing its contents. Typing merely re-syncs the binding, which is why
            // editing "fixed" it.
            //
            // The keyboard is deliberately NOT dismissed — nothing here resigns focus,
            // because the next thing a person does after sending is usually to send again,
            // and putting the keyboard away costs them a tap to say one more thing. That
            // rules out the other common fix for this (resigning first responder, or giving
            // the field a new `.id()`), both of which drop the keyboard.
            DispatchQueue.main.async { model.draft = "" }
        } label: {
            // Two layers, arrow and disc, because one tint is not readable in both states in
            // both themes: a single `.secondary` fill on black is a glyph that is simply not
            // there, which the dark render showed. The arrow is punched out in the page's own
            // colour, so enabled reads as a filled accent disc and disabled as a grey one.
            Image(systemName: "arrow.up.circle.fill")
                .font(.title2)
                .symbolRenderingMode(.palette)
                .foregroundStyle(
                    Color(.systemBackground),
                    sendable ? Color.accentColor : Color(.tertiaryLabel)
                )
        }
        .buttonStyle(.plain)
        .disabled(!sendable)
        // Stated rather than left to the glyph, which announces nothing useful.
        .accessibilityLabel("Send")
        // A disabled control is dimmed, and dimmed is also what "nothing typed yet" looks
        // like. VoiceOver gets the reason said out loud instead of inferred from a tint.
        .accessibilityHint(sendHint)
        // 44pt, because the glyph is 22 and a tap target that size is missed.
        .frame(width: 44, height: 40)
    }

    private var sendHint: String {
        if model.outbox.isSending { return "Waiting for your Mac to confirm the last message" }
        if !model.images.isSettled { return "Waiting for the images to reach your Mac" }
        return message.isEmpty ? "Type a message first" : "Sends this message to the agent"
    }

    /// Why there is no field. A sentence rather than a disabled field, because a field that
    /// cannot be used still invites typing into it, and the reason is the whole content of
    /// this state.
    ///
    /// `fixedSize` vertically so it wraps rather than truncating — the same thing the pairing
    /// screen's failure slot needed, and the longest of the three sentences runs past one line
    /// at the larger text sizes.
    private func unavailableNote(_ reason: String) -> some View {
        Text(reason)
            .font(.footnote)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: Images

    /// Whether a pasted image would be taken: there is a Mac to send it to and room for it.
    /// When not, the field's Paste is text only.
    private var canTakeImage: Bool { uploadImage != nil && model.images.remaining > 0 }

    /// The photo picker. Pasting needs no control of its own: the field's own Paste takes an
    /// image (`ComposerTextView`).
    private var imageControls: some View {
        PhotosPicker(selection: $pickedPhotos, maxSelectionCount: max(1, model.images.remaining),
                     matching: .images) {
            Image(systemName: "photo.on.rectangle")
                .font(.title3)
                .frame(width: 36, height: 40)
                .contentShape(Rectangle())
        }
        .disabled(model.images.remaining == 0)
        .accessibilityLabel("Add photo")
        .accessibilityIdentifier("composer-photo")
    }

    /// The images going with the message, each with its state and a way to take it out.
    private var imageStrip: some View {
        VStack(alignment: .leading, spacing: 4) {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(model.images.items) { item in imageTile(item) }
                }
                .padding(.top, 6)
                .padding(.trailing, 6)
            }
            // The first reason only: the tiles that failed carry the retry, and one sentence
            // says what went wrong without a list of the same sentence.
            if let reason = model.images.items.lazy.compactMap({ item -> String? in
                if case .failed(let reason) = item.state { reason } else { nil }
            }).first {
                Label(reason, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .accessibilityIdentifier("composer-images")
    }

    private func imageTile(_ item: ComposerImages.Item) -> some View {
        let failure: String? = if case .failed(let reason) = item.state { reason } else { nil }
        return ZStack {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color(.secondarySystemBackground))
            if let thumbnail = item.thumbnail {
                Image(uiImage: thumbnail)
                    .resizable()
                    .scaledToFill()
                    .opacity(item.state == .uploading ? 0.5 : 1)
            }
            if item.state == .uploading {
                ProgressView()
            } else if failure != nil {
                Button {
                    if let uploadImage { model.images.retry(item.id, upload: uploadImage) }
                } label: {
                    Image(systemName: "exclamationmark.arrow.circlepath")
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(.white, .orange)
                        .frame(width: 56, height: 56)
                        .background(Color.black.opacity(0.35))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Retry image")
                .accessibilityHint(failure ?? "")
            }
        }
        .frame(width: 56, height: 56)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(alignment: .topTrailing) {
            Button {
                model.images.remove(item.id)
            } label: {
                Image(systemName: "xmark.circle.fill")
                    .symbolRenderingMode(.palette)
                    .foregroundStyle(.white, Color(.darkGray))
                    .font(.body)
            }
            .buttonStyle(.plain)
            .offset(x: 6, y: -6)
            .accessibilityLabel("Remove image")
        }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(failure.map { "Image, not sent: \($0)" } ?? (item.state == .uploading ? "Image, sending" : "Image"))
    }

    // MARK: The outbox

    /// A message the Mac refused, with the reason it gave.
    ///
    /// **The only state that reaches here now.** `.sending`/`.accepted` show no row — the
    /// disabled Send button is the only pre-delivery cue — and `.delivered` is the inline
    /// transcript ghost (see `SessionTimelineScreen.ghostRow`), so this draws a failure
    /// outright rather than switching on a state most of which can no longer arrive.
    ///
    /// **A retryable failure gets Retry and Dismiss on a row of their own, at opposite ends.**
    /// Retry sits under the message it resends, at the leading edge; Dismiss at the trailing
    /// edge, where it always was. The row's full width lies between them (at least 44 points
    /// even on the narrowest phone), so a thumb aimed at one cannot land on the other. Side
    /// by side they would sit a few points apart,
    /// and the wrong one is not undoable: Dismiss throws the message away, Retry sends it.
    private func outboxRow(_ entry: PromptOutboxEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack(alignment: .top, spacing: 8) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(entry.text)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineLimit(3)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    if case .failed(let message) = entry.state {
                        Label(message, systemImage: "exclamationmark.triangle.fill")
                            .font(.caption)
                            .foregroundStyle(.orange)
                            .multilineTextAlignment(.leading)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                }
                .accessibilityElement(children: .combine)
                if !entry.canRetry { dismissButton(entry.id) }
            }
            if entry.canRetry {
                HStack(spacing: 0) {
                    retryButton(entry.id)
                    Spacer(minLength: 44)
                    dismissButton(entry.id)
                }
            }
        }
    }

    /// The one control here that sends: bordered, so it reads as the action and not as
    /// another caption-sized aside like Dismiss.
    private func retryButton(_ id: UUID) -> some View {
        Button {
            model.retry(id)
        } label: {
            Label("Retry", systemImage: "arrow.clockwise")
                .font(.footnote.weight(.semibold))
                .labelStyle(.titleAndIcon)
        }
        // The standard bordered size, not a forced 44-point frame: the bordered style draws its
        // capsule around whatever frame the label has, and a 44-point label made a fat pill.
        // The style's own hit area is the platform's, and Dismiss is the row's width away.
        .buttonStyle(.bordered)
        .accessibilityIdentifier("outbox-retry")
        .accessibilityHint("Sends this message to your Mac again.")
    }

    /// Built exactly as `TimelineBodyBlock`'s Copy button is — same font, same label style,
    /// same borderless button — because this app has one small worded control and a second
    /// construction for the same job reads as an unrelated widget.
    ///
    /// A button rather than the whole failure line being tappable: the reason is the thing a
    /// reader is here to read, and a paragraph that dismisses itself when touched is how
    /// somebody loses the explanation before they have finished it.
    private func dismissButton(_ id: UUID) -> some View {
        Button {
            model.dismiss(id)
        } label: {
            Label("Dismiss", systemImage: "xmark")
                .font(.caption2)
                .labelStyle(.titleAndIcon)
                .frame(minWidth: 44, minHeight: 44)
                .contentShape(Rectangle())
        }
        .buttonStyle(.borderless)
        .accessibilityIdentifier("outbox-dismiss")
        .accessibilityHint("Removes this message from the outbox. It is not sent again.")
    }
}
