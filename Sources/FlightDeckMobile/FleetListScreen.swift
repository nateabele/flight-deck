import FleetKit
import SwiftUI

struct FleetListScreen: View {
    let model: FleetModel
    @State private var confirmingUnpair = false
    /// The session being renamed, and the text so far. One optional rather than an id plus a
    /// separate string: two pieces of state can disagree — a stale title against a new id is
    /// a rename applied to the wrong tab — and this way they cannot.
    @State private var renaming: Renaming?
    /// Drives `.searchable` below. Built here rather than pulled from `FleetModel` because the
    /// candidate wiring belongs to THIS screen — see `refreshSearchCandidates()` — while the
    /// ranking and debounce machinery it owns is exactly what `SessionSearchModel` already is.
    @State private var search: SessionSearchModel
    // The navigation path lives on `FleetModel` (`model.path`) so the app-level banner can push
    // too. It is a binding path rather than plain `NavigationLink`s only because search needs
    // it: a `.conversation`/`.project` result opens only after a round trip to the Mac answers.

    init(model: FleetModel) {
        self.model = model
        _search = State(initialValue: SessionSearchModel(transport: model, macName: model.macName))
    }

    struct Renaming: Identifiable {
        let id: UUID
        var title: String
    }

    /// The session the close confirmation is about, and its name for the prompt.
    ///
    /// One optional rather than an id plus a separate `Bool`, for the reason `Renaming` is
    /// one: two pieces of state can disagree, and here the disagreement closes the wrong tab.
    /// Carrying the title too means the prompt can name what it is about — "Close this
    /// session?" over a list of eight of them is a question the reader cannot answer.
    @State private var closing: Closing?

    struct Closing: Identifiable {
        let id: UUID
        let title: String
    }

    /// What a tapped search result's round trip to the Mac said when it did not open —
    /// `nil` while nothing has failed. Holds the message text rather than the raw
    /// `FleetRequestError`, so the alert below has nothing left to switch on.
    @State private var searchOpenFailure: String?

    /// The app's voice mode, for the settings sheet. Nil in a screen built without the app (a
    /// test), which then offers no voice settings.
    @Environment(VoiceSession.self) private var voice: VoiceSession?
    @State private var showsVoiceSettings = false

    /// The intake groups this phone has closed, by intake id (`IntakeGroupStyle.encode`). The
    /// phone's own: the Mac keeps its sidebar's separately, and nothing here goes on the wire.
    @AppStorage(IntakeGroupStyle.storageKey) private var collapsedIntakesRaw = ""
    private var collapsedIntakes: Set<UUID> { IntakeGroupStyle.decode(collapsedIntakesRaw) }


    var body: some View {
        NavigationStack(path: Bindable(model).path) {
            List {
                // Empty query: today's screen, byte for byte. Non-empty: results swap in
                // whole, per the brief — nothing here is filtered in place, because the two
                // are different questions ("what's open" against "what matches") rather than
                // one list narrowed.
                if search.query.isEmpty {
                    connectionBanner
                    // Gated on `isConnected`, not just on the fleet being empty: on a cold
                    // launch or a fresh pairing the fleet is empty because nothing has arrived
                    // yet, not because there's genuinely nothing to show — and the
                    // "Connecting…" banner above already says that. Showing both at once
                    // claimed two different things about the same absence of data.
                    if model.fleet.projects.isEmpty && isConnected {
                        emptyState
                    }
                    ForEach(model.fleet.projects) { project in
                        Section {
                            let cards = Self.swarmCards(project)
                            ForEach(cards.unattached) { card in
                                swarmCard(card.swarm, project: project, title: card.title)
                            }
                            let intakes = Self.intakeRows(project)
                            // A swarm's agents sit under their intake's row (`IntakeGroupStyle`);
                            // every other session stays loose below, as before.
                            let groups = IntakeGroupStyle.layout(project, intakeRows: intakes)
                            ForEach(intakes) { intake in
                                let members = groups.byIntake[intake.id] ?? []
                                let isOpen = members.isEmpty || !collapsedIntakes.contains(intake.id)
                                let swarm = cards.byIntake[intake.id]
                                // The intake's swarm has no card of its own: its control, time left
                                // and reason live on the intake's row (`IntakeSwarmLine`).
                                intakeRow(intake, members: members, isOpen: isOpen, swarm: swarm, project: project)
                                if isOpen {
                                    ForEach(members) { session in
                                        sessionRow(session, swarm: SwarmStyle.agent(for: session.id, in: project),
                                                   insets: Self.groupSessionInsets)
                                    }
                                }
                            }
                            // Keyed on the session's tab id, never its conversation id — the
                            // latter is not stable across a re-pin and, for codex, differs
                            // from the tab id from birth.
                            // Driven by the Mac's own `isCollapsed`, not by local state: the
                            // Mac already owns this per project and emits `projectCollapsed`,
                            // so a phone keeping its own copy would disagree with the desk
                            // the moment either end toggled.
                            if !project.isCollapsed {
                                ForEach(groups.loose) { session in
                                    sessionRow(session, swarm: SwarmStyle.agent(for: session.id, in: project))
                                }
                            }
                        } header: {
                            projectHeader(project)
                        }
                        // Closed projects stack as a list of lines, not as sections of nothing.
                        .listSectionSpacing(project.isCollapsed ? .custom(4) : .default)
                    }
                } else {
                    SessionSearchResults(
                        results: search.results, footer: search.footer,
                        projects: model.fleet.projects, onTap: handleSearchTap
                    )
                }
            }
            .searchable(
                text: $search.query,
                placement: .navigationBarDrawer(displayMode: .automatic),
                prompt: "Search sessions and history"
            )
            // The default inset-grouped style STAYS, against the obvious instinct. `.plain`
            // looks like the denser choice for a terminal-adjacent list and measures as the
            // opposite one here: on an iPhone 17 Pro it puts 22pt of padding above the first
            // section header where inset-grouped puts the header flush under the bar, and its
            // inter-section gap is wider too (22pt against 17). Measured over a three-project,
            // five-session deck it ended 30pt LOWER down the screen than the style it was
            // meant to improve on. The headroom this screen was wasting was all chrome above
            // the list, not the list's own metrics.
            .opacity(isStale ? 0.5 : 1)
            .refreshable { model.reconnect() }
            // `item:` rather than `isPresented:` + a separate id, so the alert cannot outlive
            // the thing it is renaming.
            .alert("Rename session", isPresented: Binding(
                get: { renaming != nil },
                set: { if !$0 { renaming = nil } }
            )) {
                TextField("Name", text: Binding(
                    get: { renaming?.title ?? "" },
                    set: { renaming?.title = $0 }
                ))
                // Off for the same reason the composer's capitalisation is: a tab name is
                // frequently a branch or a path fragment, and a capital changes what it says.
                .textInputAutocapitalization(.never)
                .autocorrectionDisabled()
                Button("Cancel", role: .cancel) { renaming = nil }
                Button("Rename") {
                    if let renaming {
                        model.renameSession(renaming.id, to: renaming.title)
                    }
                    renaming = nil
                }
            }
            .navigationDestination(for: UUID.self) { id in
                // The session is looked up LIVE rather than captured at push time, so a
                // rename or a status change on the Mac reaches a screen that is already
                // open, and a session closed on the Mac leaves the screen able to say so
                // instead of showing a title that no longer exists. Keyed on the tab id,
                // never the conversation id — the same rule the `ForEach` above states.
                //
                // The model comes from `FleetModel` and is made once per session: built
                // here it would be rebuilt, empty, on every re-evaluation of this closure.
                SessionTimelineScreen(
                    session: model.fleet.projects
                        .flatMap(\.sessions)
                        .first { $0.id == id },
                    model: model.timelineModel(for: id),
                    onAbortBlocked: { await model.abortBlockedPrompt(session: $0) },
                    loadAccounts: { await model.accountChoices(session: $0) },
                    loadCommands: { await model.slashCommands(session: $0) },
                    uploadImage: { await model.uploadImage(session: $0, image: $1) }
                )
            }
            .navigationDestination(for: CloudRoute.self) { route in
                // Live, like the session destination above: the pane follows the Mac's
                // `session.cloud` events and says so when the last machine goes.
                let session = model.fleet.projects.flatMap(\.sessions).first { $0.id == route.session }
                SessionCloudScreen(title: session?.title, cloud: session?.cloud, commander: model)
                    // One session's screen, from its timeline or its row: voice is focused there.
                    .holdsVoiceFocus(route.session)
            }
            .navigationDestination(for: BookmarkRoute.self) { route in
                switch route {
                case .list: BookmarksScreen(model: model)
                case .document(let id): BookmarkScreen(id: id, model: model)
                }
            }
            .navigationDestination(for: IntakeRoute.self) { route in
                switch route {
                case .intake(let id):
                    IntakeScreen(id: id, model: model.flightControl.detailModel(for: id), fleet: model)
                case .round(let intake, let checkpoint):
                    RoundDetailScreen(intake: intake, checkpoint: checkpoint, model: model.flightControl.detailModel(for: intake),
                                      flightControl: model.flightControl)
                case .clarifications(let id):
                    ClarificationsScreen(intake: id, model: model.flightControl.detailModel(for: id), flightControl: model.flightControl)
                case .rounds(let intake, let preset):
                    RoundInspectorScreen(intake: intake, preset: preset, model: model.flightControl.detailModel(for: intake),
                                         flightControl: model.flightControl)
                case .plan(let intake, let checkpoint):
                    PlanOutlineScreen(intake: intake, checkpoint: checkpoint, flightControl: model.flightControl)
                        .allowsLandscape()
                case .thread(let intake, let thread):
                    ThreadScreen(intake: intake, threadID: thread, flightControl: model.flightControl)
                case .reviewTask(let intake, let task):
                    ReviewTaskScreen(intake: intake, taskID: task, model: model.flightControl.detailModel(for: intake),
                                     review: model.flightControl.reviewModel(for: intake), flightControl: model.flightControl)
                case .reader(let intake, let checkpoint, let block, let changes):
                    PlanReaderScreen(intake: intake, checkpoint: checkpoint, startBlock: block, changes: changes,
                                     flightControl: model.flightControl)
                        .allowsLandscape()
                }
            }
            // Inline, not the default large title. A large title costs roughly 52pt of height
            // to render one unchanging word on the one screen in this app that has nothing but
            // a list to show.
            .navigationTitle("Sessions")
            .navigationBarTitleDisplayMode(.inline)
            .sheet(isPresented: Bindable(model.newIntake).isPresented) {
                NewIntakeSheet(model: model.newIntake, projects: model.fleet.projects.filter(NewIntakeModel.offers))
            }
            .toolbar {
                // The Mac's name rides in the title area as a subtitle rather than taking a
                // list row of its own. It is context, not content: there is only ever one
                // paired Mac, and it was costing a full row plus that row's separators and
                // section gap at the very top of the list, immediately above the section
                // header that actually organises things. `navigationSubtitle` would be the
                // natural home for this and is iOS 26+; the deployment target is 17, so this
                // is the `.principal` slot doing the same job by hand.
                ToolbarItem(placement: .principal) {
                    VStack(spacing: 0) {
                        Text("Sessions").font(.headline)
                        if let mac = model.mac {
                            Text(mac.macName)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                // Absent for a Mac that keeps no bookmarks, rather than a button to an empty screen.
                if let bookmarks = model.fleet.bookmarks {
                    ToolbarItem(placement: .topBarLeading) {
                        BookmarksButton(new: bookmarks.count(where: \.isNew)) { model.path.append(BookmarkRoute.list) }
                    }
                }
                // Behind a menu rather than sitting in the toolbar as a bare destructive
                // button. Unpairing is rare and irreversible without the Mac in hand; it does
                // not earn the one always-visible action slot on the screen.
                // Voice mode on and off (voice spec §4.1). Its own slot rather than a menu row:
                // it is used every time voice is, and its fill says whether voice is on.
                ToolbarItem { VoiceToggle() }
                ToolbarItem {
                    Menu {
                        if voice != nil {
                            Button("Voice settings…") { showsVoiceSettings = true }
                        }
                        Button("Unpair…", role: .destructive) { confirmingUnpair = true }
                    } label: {
                        Label("More", systemImage: "ellipsis.circle")
                    }
                }
            }
            .sheet(isPresented: $showsVoiceSettings) {
                if let voice { VoiceSettingsSheet(settings: voice.settings) }
            }
            .confirmationDialog(
                "Unpair from \(model.macName)? This phone will stop receiving your sessions.",
                isPresented: $confirmingUnpair, titleVisibility: .visible
            ) {
                Button("Unpair", role: .destructive) { model.unpair() }
            }
            // `item:`-shaped for the same reason renaming and closing are: the message text is
            // computed once, into `searchOpenFailure`, so the alert itself has nothing left to
            // switch on and cannot outlive the tap that set it.
            .alert("Couldn't Open Conversation", isPresented: Binding(
                get: { searchOpenFailure != nil },
                set: { if !$0 { searchOpenFailure = nil } }
            )) {
                Button("OK", role: .cancel) { searchOpenFailure = nil }
            } message: {
                Text(searchOpenFailure ?? "")
            }
            // The candidate wiring. `FleetModel` deliberately does not push these itself — see
            // `PhoneSearchCandidates`' own doc comment — so this screen rebuilds them on every
            // moment either input can change: first appearance, a fleet event (a session
            // opened, closed or renamed), and the catalogue's own async replies (there is no
            // catalogue-changed event; `refreshConversations` just overwrites the property, so
            // watching it is the only way to notice a reply landed).
            .onAppear { refreshSearchCandidates() }
            .onChange(of: model.fleet) { _, _ in refreshSearchCandidates() }
            .onChange(of: model.conversationCatalogue) { _, _ in refreshSearchCandidates() }
        }
        // Every screen under the stack can open a transcript's file links — see `FileLinkRouting`.
        .environment(\.fileReader, model)
        .environment(\.visualLoader, model.visualLoader)
    }

    private func refreshSearchCandidates() {
        search.candidatesChanged(Self.searchCandidates(
            projects: model.fleet.projects, catalogue: model.conversationCatalogue
        ))
    }

    /// What actually gets composed from which inputs — pulled out as a `static func`, the same
    /// as `agentGroups(in:)` and `localDestination(for:in:)` above, so a fleet update and a
    /// catalogue reply can each be checked to reach `PhoneSearchCandidates.build` without
    /// rendering the screen. The `.onChange` triggers that call this on a fleet or catalogue
    /// change stay build-verified only — SwiftUI's own reaction to a `@State` mutation isn't
    /// independently observable from a unit test — but *this* is the part that can actually be
    /// wrong: the wrong projects, the wrong catalogue, or a catalogue reply silently dropped.
    ///
    /// `catalogue` is nil-coalesced to empty here rather than at the call site, matching
    /// `FleetModel.conversationCatalogue`'s own optionality — there is no
    /// `WireConversationCatalogue.empty` static, and a phone that has not yet heard back from
    /// the Mac must still rank the names it already has.
    static func searchCandidates(
        projects: [WireProject], catalogue: WireConversationCatalogue?
    ) -> [NameCandidate] {
        PhoneSearchCandidates.build(
            projects: projects,
            catalogue: catalogue ?? WireConversationCatalogue(conversations: [], sessionActivity: [:])
        )
    }

    /// The two tap outcomes that resolve without a round trip to the Mac — pulled out as a
    /// pure function, tested directly, so the belief this replaced cannot quietly come back.
    /// The brief said `.project` should open through `FleetConnector.requestOpenConversation`,
    /// "the same as a transcript hit" — but a project candidate's `conversationID` is always
    /// `nil` (see `PhoneSearchCandidates.build`) and `FleetService.openConversation` hard-requires
    /// a real conversation UUID, so that call would fail every time. `SearchResultKind.project`'s
    /// own doc comment says what activating it actually means — "selects the project's first
    /// session" — which is a local lookup, the same as `.session` already is.
    ///
    /// `.conversation` is not reachable through here: it always needs the Mac, since it may
    /// name a conversation with no open tab at all.
    static func localDestination(for result: SearchResult, in projects: [WireProject]) -> UUID? {
        switch result.kind {
        case .session(let id):
            return id
        case .project:
            return projects.first(where: { $0.path == result.projectPath })?.sessions.first?.id
        case .conversation:
            return nil
        }
    }

    /// What a tap on a search result does. `.session` and `.project` resolve locally, through
    /// `localDestination(for:in:)` above. `.conversation` is the one case that genuinely needs
    /// the Mac, for a conversation with no tab of its own yet.
    private func handleSearchTap(_ result: SearchResult) {
        switch result.kind {
        case .session, .project:
            guard let id = Self.localDestination(for: result, in: model.fleet.projects)
            else { return }
            model.path.append(id)
        case .conversation(let conversationID):
            model.requestOpenConversation(
                conversationID: conversationID, projectPath: result.projectPath
            ) { outcome in
                switch outcome {
                case .success(let id):
                    if let offset = result.offset {
                        model.timelineModel(for: id).openAt(offset)
                    }
                    model.path.append(id)
                case .failure(let error):
                    // Task 7 was re-opened specifically to split `unknown_conversation` from
                    // `launch_failed` — see `TimelineFrames.FleetRequestError`'s doc comment —
                    // and a tap that folded every code (plus `.disconnected`) into silence made
                    // that split unreachable from here. Surfaced, not silent.
                    searchOpenFailure = Self.searchOpenFailureMessage(
                        for: error, macName: model.macName
                    )
                }
            }
        }
    }

    /// Copy for a tapped search result's conversation that would not open — named the same
    /// three ways the failure itself is: unreachable, not found, and found-but-refused. An
    /// unrecognised `.server` code falls to the generic line rather than staying silent, the
    /// same rule `SessionTimelineModel.message(for:)` follows for the same reason.
    ///
    /// Internal rather than private so the mapping can be asserted directly — the same
    /// reasoning `SessionTimelineModel.message(for:)` gives for its own visibility: several of
    /// these need a Mac in a state no test on this side can put it in.
    static func searchOpenFailureMessage(for error: FleetRequestError, macName: String) -> String {
        switch error {
        case .disconnected:
            return "Couldn't reach \(macName). Check that it's awake and on the same network."
        case .server(let code):
            switch code {
            case "unknown_conversation":
                return "\(macName) couldn't find that conversation. It may have been removed."
            case "launch_failed":
                return "\(macName) found that conversation but couldn't open it — the account "
                    + "it needs may be missing or signed out."
            // A cloud session whose repository has no checkout the Mac could find: the Mac is
            // now showing its folder picker, so the next step is there, not here.
            case "needs_mac":
                return "Choose a folder on \(macName) to open this cloud session in."
            case "no_repository":
                return "This cloud session has no repository to teleport into."
            case "account_unavailable":
                return "\(macName) isn't signed in to the account that owns this cloud session."
            default:
                return "\(macName) couldn't open that conversation."
            }
        }
    }

    /// A swarm card shown on top of a project's section, with the title it carries.
    struct TopSwarmCard: Identifiable, Equatable {
        /// The swarm's id; a stable stand-in for a swarm that has none (an older Mac's summed one).
        let id: String
        let swarm: WireSwarm
        /// Nil for an older Mac's one summed swarm, which needs none.
        let title: String?
    }

    /// A project's swarms split for the list: one card under its intake's row when that row is
    /// shown, every other on top — a card whose intake has no row (it is archived or not listed)
    /// must not vanish with its Pause control. A closed project draws none: its header counts a
    /// swarm that needs you (`ProjectTally`) and its menu pauses each (`swarmControls`). It used to
    /// put every card back, so closing a project made it taller. A card on top is titled with its intake's title when the phone knows it, else "Ready tasks". `swarms` is nil
    /// from an older Mac, whose one summed `swarm` is then the only card.
    static func swarmCards(_ project: WireProject) -> (unattached: [TopSwarmCard], byIntake: [UUID: WireSwarm]) {
        guard !project.isCollapsed else { return ([], [:]) }
        guard let swarms = project.swarms else {
            return (project.swarm.map { [TopSwarmCard(id: project.id.uuidString, swarm: $0, title: nil)] } ?? [], [:])
        }
        let rendered = Set(intakeRows(project).map(\.id))
        let titles = Dictionary((project.intakes ?? []).map { ($0.id, $0.title) }) { first, _ in first }
        var byIntake: [UUID: WireSwarm] = [:]
        var unattached: [TopSwarmCard] = []
        var unnamed = 0
        for swarm in swarms {
            if let intake = swarm.intake, rendered.contains(intake), byIntake[intake] == nil {
                byIntake[intake] = swarm
                continue
            }
            let id: String
            if let swarmID = swarm.id {
                id = swarmID.uuidString
            } else {
                id = "\(project.id.uuidString)/\(swarm.intake?.uuidString ?? "ready")/\(unnamed)"
                unnamed += 1
            }
            unattached.append(TopSwarmCard(id: id, swarm: swarm, title: swarm.intake.flatMap { titles[$0] } ?? "Ready tasks"))
        }
        return (unattached, byIntake)
    }

    /// Pause and Resume name the swarm only when it has an id: an older Mac ignores the key and
    /// would act on every swarm in the project.
    private func swarmCard(_ swarm: WireSwarm, project: WireProject, title: String?,
                           insets: EdgeInsets = Self.rowInsets) -> some View {
        let key = swarm.id ?? project.id
        return SwarmCard(swarm: swarm, inFlight: model.swarmInFlight.contains(key),
                         onPause: { model.setSwarmPaused(true, project: project.id, swarm: swarm.id) },
                         onResume: { model.setSwarmPaused(false, project: project.id, swarm: swarm.id) },
                         message: model.swarmMessages[key], title: title)
            .listRowInsets(insets)
    }

    /// An intake's row: a leading chevron that opens and closes its session group, then the row
    /// that pushes the intake's screen.
    ///
    /// The chevron is a `.borderless` button inside the link's label, which is what gives it its
    /// own tap: a borderless button in a list row takes the touches on itself and leaves the rest
    /// of the row to the link. Leading, not trailing — the trailing edge already carries the
    /// link's `›`, and a second chevron beside it would read as the same thing. Every intake row
    /// reserves the column, so titles line up whether or not a row has a group to open.
    private func intakeRow(_ intake: WireIntakeSummary, members: [WireSession], isOpen: Bool,
                           swarm: WireSwarm?, project: WireProject) -> some View {
        NavigationLink(value: IntakeRoute.intake(intake.id)) {
            HStack(spacing: 0) {
                if members.isEmpty {
                    Color.clear.frame(width: Self.chevronColumn, height: 1)
                } else {
                    Button {
                        toggleIntakeGroup(intake.id)
                    } label: {
                        Image(systemName: "chevron.right")
                            .font(.footnote.weight(.semibold))
                            .foregroundStyle(Color.secondary)
                            .rotationEffect(.degrees(isOpen ? 90 : 0))
                            .frame(width: Self.chevronColumn, height: 44)
                            .contentShape(Rectangle())
                    }
                    .buttonStyle(.borderless)
                    // A borderless button tints its label with the accent; the project header's
                    // chevron is plain secondary, and this one matches it.
                    .tint(Color.secondary)
                    .accessibilityLabel(isOpen ? "Collapse \(intake.title)" : "Expand \(intake.title)")
                    .accessibilityIdentifier("intake-group-toggle")
                }
                let key = swarm.map { $0.id ?? project.id }
                IntakeRow(summary: intake, offset: model.flightControl.macClockOffset, frozenAt: frozenAt,
                          collapsed: isOpen ? nil : .init(count: members.count, tally: IntakeGroupStyle.tally(members)),
                          swarm: IntakeSwarmLine.make(swarm, message: key.flatMap { model.swarmMessages[$0] },
                                                      completed: intake.execution == "completed",
                                                      landingNeedsYou: intake.landingNeedsYou),
                          swarmBusy: key.map { model.swarmInFlight.contains($0) } ?? false,
                          onSwarmControl: { control in
                              model.setSwarmPaused(control == .pause, project: project.id, swarm: swarm?.id)
                          })
            }
        }
        .listRowInsets(Self.intakeInsets)
        .contextMenu {
            // The row's button does one thing at a time; the long press offers both (Pause now for a
            // draining swarm, whose button resumes).
            if let swarm {
                let key = swarm.id ?? project.id
                if SwarmStyle.canPause(swarm) {
                    Button {
                        model.setSwarmPaused(true, project: project.id, swarm: swarm.id)
                    } label: { Label("Pause Swarm", systemImage: "pause") }
                    .disabled(model.swarmInFlight.contains(key))
                }
                if SwarmStyle.canResume(swarm) {
                    Button {
                        model.setSwarmPaused(false, project: project.id, swarm: swarm.id)
                    } label: { Label("Resume Swarm", systemImage: "play") }
                    .disabled(model.swarmInFlight.contains(key))
                }
            }
        }
    }

    /// Flips one intake's group, springing its rows in or out. Prunes ids no project lists any
    /// more, but only while connected: a cached fleet cannot say an intake is gone.
    private func toggleIntakeGroup(_ id: UUID) {
        let listed: Set<UUID>? = isConnected
            ? Set(model.fleet.projects.flatMap { $0.intakes ?? [] }.map(\.id)) : nil
        let next = IntakeGroupStyle.toggling(id, in: collapsedIntakes, listed: listed)
        withAnimation(.spring(response: 0.36, dampingFraction: 0.86)) {
            collapsedIntakesRaw = IntakeGroupStyle.encode(next)
        }
    }

    /// The chevron's column: also the whole of the row's leading inset, so the chevron's tap
    /// target runs from the list's edge to the intake tile.
    static let chevronColumn: CGFloat = 36
    static let intakeInsets = EdgeInsets(top: 4, leading: 0, bottom: 4, trailing: 16)
    /// A grouped session's status glyph (18pt wide) centred under the intake's 26pt tile.
    static let groupSessionInsets = EdgeInsets(top: 6, leading: chevronColumn + 4, bottom: 6, trailing: 16)

    /// Ordered intakes for a project's section; empty when collapsed or when there are none.
    static func intakeRows(_ project: WireProject) -> [WireIntakeSummary] {
        project.isCollapsed ? [] : IntakeRowStyle.ordered(project.intakes ?? [])
    }

    /// Clocks freeze at the last moment the Mac was live, so a stale list never keeps counting
    /// — including a list restored from disk that is still waiting for its first connection.
    private var frozenAt: Date? {
        if case .lost = model.state { return model.lastLive }
        return model.isShowingCache ? model.lastLive : nil
    }

    /// Tighter than the platform default, and the only lever pulled for density that touches
    /// the rows themselves. It is padding, not type: the text keeps its own size at every
    /// Dynamic Type setting and the row grows to fit it, so a large-text user loses nothing a
    /// default-text user does not.
    ///
    /// What it actually buys, measured rather than assumed: nothing at all on a one-line row,
    /// which is floored at 52pt either way, and 14pt on a two-line one — a `waiting` session,
    /// whose reason caption sits under its title, drops from 66pt to the same 52pt as its
    /// neighbours instead of standing a quarter taller than them. It also takes 7pt off every
    /// section header.
    ///
    /// Not `private`: `SessionSearchResults` reuses it too, so a session row and a search
    /// result row sit at the same density in the one list they can both appear in.
    static let rowInsets = EdgeInsets(top: 6, leading: 16, bottom: 6, trailing: 16)

    /// Every row opens its session, and what looks tappable is tappable.
    ///
    /// This used to be a `Button` only for an unread row, and the reason was sound at the
    /// time: `markRead` was the only action the screen had, so every other row highlighted
    /// under a finger, absorbed the touch and did nothing — which came back from testing
    /// twice as "tapping sessions does nothing". Opening a session is what was missing, and
    /// now it exists; the rule that produced the narrower `Button` is the same rule that
    /// makes every row a link today.
    ///
    /// **The link is the row's only gesture, and that is the whole point.** It used to carry
    /// a `.simultaneousGesture(TapGesture())` alongside, to send `markRead` on the way past,
    /// on the theory that a gesture *beside* a `NavigationLink` avoids the two competing
    /// recognisers a `Button` *around* one would create. It does not — it creates the same
    /// two — and that is how "tapping sessions does nothing" came back a third time. What it
    /// looked like on a real phone: the first row tapped opened, and from the moment you came
    /// back from it no row in the list would open again. Every one of those taps was
    /// recognised — UIKit logged them — and no push ever followed, because the extra
    /// recogniser had claimed the touch and the `List` row's own tap handling never saw it.
    ///
    /// So there is nothing left to race. The row is a link and the link pushes; the read mark
    /// has moved to `SessionTimelineModel.open()`, which runs when the conversation is
    /// actually on screen. That is also the truer reading of spec §8 — the mark means "I have
    /// looked at this", and a tap that never opened anything is not a look.

    /// A swarm as the header's menu offers it: what to send, and the words for it.
    struct SwarmMenuItem: Identifiable, Equatable {
        let id: String
        let swarm: UUID?
        let pauses: Bool
        let label: String
    }

    /// Pause and Resume for every swarm a closed project hides; empty for an open one, whose rows
    /// carry the controls. A swarm is named once the project has several.
    static func swarmControls(_ project: WireProject) -> [SwarmMenuItem] {
        guard project.isCollapsed else { return [] }
        let swarms = project.swarms ?? project.swarm.map { [$0] } ?? []
        let titles = Dictionary((project.intakes ?? []).map { ($0.id, $0.title) }) { first, _ in first }
        return swarms.enumerated().flatMap { index, swarm -> [SwarmMenuItem] in
            let name = swarms.count > 1 ? swarm.intake.flatMap { titles[$0] } ?? "Ready tasks" : "Swarm"
            return [(true, SwarmStyle.canPause(swarm)), (false, SwarmStyle.canResume(swarm))].filter(\.1).map { pauses, _ in
                SwarmMenuItem(id: "\(index)/\(pauses)", swarm: swarm.id, pauses: pauses,
                              label: "\(pauses ? "Pause" : "Resume") \(name)")
            }
        }
    }

    /// A project's header: a chevron that collapses it, its name, what it needs, and a `+`. Closed,
    /// it says what its rows would have (`ProjectTally`); open, they say it, and only its plans that
    /// need you are counted here.
    ///
    /// The `Button` is everything left of the `+` rather than the glyph alone, because a 12pt
    /// chevron is well under the 44pt touch target the platform asks for, and the rest of the line
    /// is dead space that wants the same job: tap to open, hold for the swarms' controls.
    private func projectHeader(_ project: WireProject) -> some View {
        let tally = project.isCollapsed
            ? ProjectTally(project, failed: Set(model.swarmMessages.keys)) : ProjectTally()
        let plans = project.isCollapsed ? 0 : IntakeRowStyle.plansNeedingYou(project.intakes)
        return HStack(spacing: 8) {
            // A `Menu` with a primary action, as the `+` is, not a `Button` with a `.contextMenu`:
            // a list's section header never shows a context menu (checked on iOS 26).
            Menu {
                Button(project.isCollapsed ? "Expand" : "Collapse", systemImage: "chevron.right") {
                    model.setCollapsed(!project.isCollapsed, project: project.id)
                }
                ForEach(Self.swarmControls(project)) { item in
                    Button(item.label, systemImage: item.pauses ? "pause" : "play") {
                        model.setSwarmPaused(item.pauses, project: project.id, swarm: item.swarm)
                    }
                    .disabled(model.swarmInFlight.contains(item.swarm ?? project.id))
                }
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.right")
                        .font(.caption2.weight(.semibold))
                        // Rotated rather than swapped for `chevron.down`: rotation animates
                        // through the intermediate angles, and a glyph swap cannot.
                        .rotationEffect(.degrees(project.isCollapsed ? 0 : 90))
                        .animation(.easeInOut(duration: 0.15), value: project.isCollapsed)
                        .foregroundStyle(.secondary)
                    Text(project.name)
                        .font(.footnote.monospaced().weight(tally.needsYou > 0 ? .semibold : .regular))
                        // `Color`, not the hierarchical `.primary`: a list header resolves that one
                        // against its own grey, and the name that needs you read no louder.
                        .foregroundStyle(tally.needsYou > 0 ? Color.primary : Color.secondary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer(minLength: 4)
                    if project.isCollapsed {
                        ProjectTallyView(tally: tally)
                    } else if plans > 0 {
                        NeedsYouBadge(symbol: "list.bullet.clipboard.fill", count: plans)
                    }
                }
                .frame(minHeight: 28)
                .contentShape(Rectangle())
            } primaryAction: {
                model.setCollapsed(!project.isCollapsed, project: project.id)
            }
            .buttonStyle(.plain)
            .accessibilityLabel(project.isCollapsed
                ? "Expand \(project.name)" : "Collapse \(project.name)")
            // The counts are inside the button, whose label replaces theirs.
            .accessibilityValue(([project.sessions.count == 1 ? "1 session" : "\(project.sessions.count) sessions"]
                + tally.words + (plans == 0 ? [] : ["\(plans) \(plans == 1 ? "plan needs" : "plans need") you"]))
                .joined(separator: ", "))

            // Tap creates with the project's defaults; press and hold opens the menu. A plain
            // `Menu` would make the common case a two-step, and `primaryAction` is what keeps
            // the tap immediate while leaving the long press its own job.
            Menu {
                newSessionMenu(for: project)
            } label: {
                Image(systemName: "plus")
                    .font(.footnote.weight(.semibold))
                    .frame(width: 28, height: 28)
                    .contentShape(Rectangle())
            } primaryAction: {
                model.newSession(inProject: project.id)
            }
            .disabled(model.newSessionOptions[project.id]?.isEmpty == true)
            .accessibilityLabel("New session in \(project.name)")
        }
        .listRowInsets(Self.rowInsets)
    }

    /// The project's New Session rows, mirroring the menu at the foot of the desktop sidebar.
    ///
    /// **Drawn from the Mac's answer, never rebuilt here.** Which agents appear, in what order,
    /// flat or nested, and which account wears the tick are all decided by
    /// `NewSessionAffordance.menu` on the Mac; a second implementation on this side would drift
    /// the first time one of those rules moved. This only chooses how a row looks.
    ///
    /// **A project with no answer yet still gets a row.** That is the request in flight, or a
    /// Mac older than this feature which will never send one — so the fallback is a supported
    /// state, not a placeholder. A project answered with *no* rows is the other thing entirely:
    /// nothing can be launched, and the `+` above is disabled rather than offering a tap that
    /// can only fail.
    @ViewBuilder
    private func newSessionMenu(for project: WireProject) -> some View {
        // First, apart from the session rows: it starts a different kind of work, and the tap on
        // the `+` itself stays a new session.
        if NewIntakeModel.offers(project) {
            Button {
                model.newIntake.present(project: project.id)
            } label: {
                Label("New Intake…", systemImage: "sparkles")
            }
            Divider()
        }
        let options = model.newSessionOptions[project.id]
        if let options, !options.isEmpty {
            // Grouped by agent, in arrival order — `Dictionary(grouping:)` would lose it, and
            // the order is the ⌘N ladder.
            ForEach(agentGroups(in: options), id: \.agent) { group in
                if group.rows.count == 1, group.rows[0].accountName == nil {
                    newSessionRow(project: project, option: group.rows[0], flat: true)
                } else {
                    Menu("New \(group.name) Session") {
                        ForEach(group.rows, id: \.index) { option in
                            newSessionRow(project: project, option: option, flat: false)
                        }
                    }
                }
            }
        } else if options == nil {
            Button {
                model.newSession(inProject: project.id)
            } label: {
                Label("New session", systemImage: "plus")
            }
        }

        // Below the New rows, and only when there is something to offer: an empty section
        // would render its header over nothing. This is the phone's only undo for a close —
        // ⌘⇧T is a Mac chord and the swipe that closes a tab has no counterpart here.
        let closed = Self.closedRows(in: model.recentlyClosed, forProjectAt: project.path)
        if !closed.isEmpty {
            Section("Recently Closed") {
                ForEach(closed) { session in
                    Button {
                        model.reopenClosed(session.id)
                    } label: {
                        Label(session.title, systemImage: "arrow.uturn.backward")
                    }
                }
            }
        }
    }

    /// One row. The tick marks the account a plain tap would use, and **only inside a
    /// submenu**: on an agent's only account it would mark a choice that was never offered —
    /// the same rule, for the same reason, as `SessionSidebar.newSessionMenuRow`.
    @ViewBuilder
    private func newSessionRow(
        project: WireProject, option: WireNewSessionOption, flat: Bool
    ) -> some View {
        let name = flat ? "New \(option.agentName) Session" : (option.accountName ?? option.agentName)
        Button {
            model.newSession(inProject: project.id, agent: option.agent, accountIndex: option.index)
        } label: {
            if !flat, option.isDefault {
                Label(name, systemImage: "checkmark")
            } else {
                Text(name)
            }
        }
    }

    /// The rows an agent at a time, keeping the order they arrived in.
    struct AgentGroup: Equatable {
        let agent: String
        let name: String
        let rows: [WireNewSessionOption]
    }

    /// **Order preserved, never sorted.** Position is what binds an agent to its keyboard chord
    /// on the Mac, so a phone that sorted would quietly disagree with the sidebar about what
    /// ⌘N does. Tested rather than trusted — see `FleetListScreenTests`.
    static func agentGroups(in options: [WireNewSessionOption]) -> [AgentGroup] {
        var order: [String] = []
        var rows: [String: [WireNewSessionOption]] = [:]
        var names: [String: String] = [:]
        for option in options {
            if rows[option.agent] == nil {
                order.append(option.agent)
                names[option.agent] = option.agentName
            }
            rows[option.agent, default: []].append(option)
        }
        return order.map {
            AgentGroup(agent: $0, name: names[$0] ?? $0, rows: rows[$0] ?? [])
        }
    }

    private func agentGroups(in options: [WireNewSessionOption]) -> [AgentGroup] {
        Self.agentGroups(in: options)
    }

    /// This project's reopenable tabs, most recent first, capped for the menu.
    ///
    /// **The cap is applied here, not on the wire.** `ClosedSessionHistory.depth` is the Mac's
    /// own business and a second cap on the wire would be a number to keep in sync; this is a
    /// statement about how long a phone menu should be, which is only ever a phone question.
    ///
    /// Order is the Mac's and is never re-sorted, for `agentGroups`' reason: the stack decides
    /// recency and a phone that sorted its copy would disagree with ⌘⇧T about what is newest.
    static func closedRows(
        in closed: [WireClosedSession], forProjectAt path: String
    ) -> [WireClosedSession] {
        Array(closed.lazy.filter { $0.projectPath == path }.prefix(5))
    }

    struct UnreadAction: Equatable {
        let title: String        // "Unread" | "Read"
        let systemImage: String  // "circle.fill" | "circle"
        let marksUnread: Bool
    }

    /// The leading swipe button's label and behaviour for one session — the same job as
    /// `agentGroups(in:)` above: a pure decision pulled out of the row so the unit suite can
    /// assert it without rendering the thing that reads it.
    static func unreadAction(for session: WireSession) -> UnreadAction {
        session.isUnread
            ? UnreadAction(title: "Read", systemImage: "circle", marksUnread: false)
            : UnreadAction(title: "Unread", systemImage: "circle.fill", marksUnread: true)
    }

    private func sessionRow(_ session: WireSession, swarm: WireSwarmAgent? = nil,
                            insets: EdgeInsets = Self.rowInsets) -> some View {
        NavigationLink(value: session.id) {
            Self.row(session, swarm: swarm, onCloud: { model.path.append(CloudRoute(session: session.id)) })
        }
        .listRowInsets(insets)
        // `allowsFullSwipe: true`, the mirror image of the trailing lane's `false` below —
        // and for the mirror-image reason. Unread/read is a fact, and the same flick that set
        // it puts it back, so the deliberateness a required tap buys the destructive lane is
        // not worth charging for here — with one caveat: nothing here is set optimistically
        // (`FleetModel.swift:234-238`), so a second full swipe undoes the first only once the
        // Mac's `unreadChanged` echo has landed and the button has relabelled itself; fired
        // before that, it repeats the same command instead of reversing it.
        //
        // **Why a toggle, not a bare "Mark as Unread" button.** The read mark is set
        // automatically by `SessionTimelineModel.open()`, which runs the moment a conversation
        // reaches the screen. So without a way to mark read again from this list, the only way
        // to undo an accidental Unread swipe is to open the session, which is the one thing the
        // reader swiped to avoid doing. The toggle makes the gesture its own undo.
        .swipeActions(edge: .leading, allowsFullSwipe: true) {
            let unread = Self.unreadAction(for: session)
            Button {
                if unread.marksUnread {
                    model.markUnread(session.id)
                } else {
                    model.markRead(session.id)
                }
            } label: {
                Label(unread.title, systemImage: unread.systemImage)
            }
            .tint(.blue)
            // Second, not first: staying off the full swipe above is correct here, because
            // this opens a text prompt rather than restoring a fact the same gesture undoes.
            Button {
                renaming = Renaming(id: session.id, title: session.title)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            .tint(.indigo)
        }
        // `allowsFullSwipe: false`, which is the whole safety story for this gesture. A full
        // swipe closes on release with nothing in between, and this is the one action on the
        // screen that destroys something — a flick while scrolling a list of live sessions
        // would be indistinguishable from an intentional close. Requiring the button means
        // the destructive step is always a second, deliberate tap.
        .swipeActions(edge: .trailing, allowsFullSwipe: false) {
            Button(role: .destructive) {
                model.closeSession(session.id)
            } label: {
                Label("Close", systemImage: "xmark")
            }
        }
        // Long press, alongside both swipe lanes now — not for anything exclusive to it
        // any more. The trailing lane above still holds exactly one destructive verb and
        // nothing else — that has not changed. A second lane, on the *leading* edge, is a
        // different judgement, made above; the menu stays regardless, because it is the
        // discoverable route — a reader finds it by holding a row — and the place a Mac
        // reader already knows to look.
        //
        // **The items, their order and the divider all mirror `SessionSidebar`'s menu**, and
        // the mirroring is the point rather than a coincidence: this is the same fleet seen
        // from a second screen, and a reader who knows where "Mark as Unread" sits on the Mac
        // should not have to learn a second arrangement to find it here.
        .contextMenu {
            // Plain, not a toggle like the swipe lane's version of this same action above: a
            // menu shows every verb at once and can afford one that only ever means one thing,
            // where a swipe lane spends its one slot for this verb on a no-op half the time if
            // it does not toggle. Matches `SessionSidebar.swift:276` on the Mac, which keeps
            // the same asymmetry for the same reason.
            Button {
                model.markUnread(session.id)
            } label: {
                // The dot the row itself draws when a session is unread, rather than mail's
                // envelope: what this restores is `SessionStatusGlyph`'s fill, and naming it
                // with a different metaphor than the thing it changes is how a menu item ends
                // up meaning something slightly other than what it does.
                Label("Mark as Unread", systemImage: "circle.fill")
            }
            Divider()
            Button {
                // Seeded with the CURRENT title, so the common edit is a word changed rather
                // than a name retyped.
                renaming = Renaming(id: session.id, title: session.title)
            } label: {
                Label("Rename", systemImage: "pencil")
            }
            // **Confirmed, where the swipe lane's Close is not**, and the asymmetry is
            // deliberate rather than an inconsistency. The swipe already spends two separate
            // gestures on the way here — `allowsFullSwipe: false` means the lane opens and
            // then waits to be tapped — so it has the deliberateness built into the gesture.
            // A menu item does not: it is one tap, on a control that opened under the finger
            // that was already resting on the row. So this one asks.
            Button(role: .destructive) {
                closing = Closing(id: session.id, title: session.title)
            } label: {
                Label("Close Session", systemImage: "xmark")
            }
        }
        // `item:` rather than `isPresented:` plus a separate id, for the reason the rename
        // alert takes the same shape: the dialog cannot outlive the session it is about, so
        // a fleet event that removes the row while the prompt is up cannot leave a Close
        // pointed at whatever id took its place.
        .confirmationDialog(
            "Close “\(closing?.title ?? "")”?",
            isPresented: Binding(
                get: { closing != nil },
                set: { if !$0 { closing = nil } }
            ),
            titleVisibility: .visible
        ) {
            Button("Close Session", role: .destructive) {
                if let closing { model.closeSession(closing.id) }
                closing = nil
            }
            Button("Cancel", role: .cancel) { closing = nil }
        } message: {
            // **Recoverable, and it names where.** A close from the phone runs the same
            // `SessionStore.closeSession` a local one does, which records the whole session —
            // id and pinned conversation included — so the Mac's "Reopen Closed Session"
            // rebuilds this tab *on the same conversation* rather than starting a fresh one.
            // Saying so is the difference between a reader deciding this is reversible and a
            // reader deciding not to risk it; saying it without naming the Mac would be a
            // promise this screen cannot keep, because there is no reopen from here.
            Text("The agent stops. You can bring it back with Reopen Closed Session on your "
                 + "Mac, and it resumes this conversation.")
        }
    }

    /// The font is set HERE, on the title itself, and not once on the enclosing `List`.
    ///
    /// `List { … }.font(…)` looks like it dresses every row, and it does not: a `List` hands
    /// its rows to the platform's own cell machinery, which resolves each row's content in
    /// an environment of its own rather than the one the modifier wrote. The result is not
    /// even uniformly wrong — some rows inherited the monospaced font and their neighbours
    /// rendered in the system font, in the same list, which is what sent this back from
    /// testing. (Rendering the identical hierarchy offscreen on the Mac shows the stronger
    /// form: *no* row content inherits it there, headers included, and only the `Text`s that
    /// name their own font survive.)
    ///
    /// So every `Text` in this file names its own font — the section headers, the banners,
    /// the empty state and the trailing subagent count already did, and the title was the one
    /// that did not. The terminal idiom is deliberate (see the headers' `.monospaced()`), so
    /// it is stated where it has to hold rather than inherited from a container that cannot
    /// be relied on to pass it down.
    ///
    /// `static`, and not `private` — the same reasoning `rowInsets` above already gives, and
    /// for the same reader: `SessionSearchResults` reuses this row outright for a `.session`
    /// result rather than drawing a second, thinner one that cannot show `waitingFor`.
    /// `highlighted` is empty for the plain fleet list, where nothing has matched a query, and
    /// carries `SearchResult.highlightedRanges` when a search result calls this — routed
    /// through `SessionSearchResults.highlighted`, the one place that turns a range into
    /// underline styling, so a session row and a name row agree on what "matched" looks like.
    ///
    /// `onCloud` is what the cloud icon does when tapped. Nil (a search result, which has no
    /// route to push from there) draws the icon as a plain glyph; the icon is drawn at all only
    /// when the session has live cloud machines.
    static func row(_ session: WireSession, swarm: WireSwarmAgent? = nil, highlighted ranges: [Range<String.Index>] = [],
                    onCloud: (() -> Void)? = nil) -> some View {
        HStack(spacing: 8) {
            SessionStatusGlyph(session: session)
            // Gated on `activity` existing, not just on the flag: a fresh pairing (or a
            // relaunch) can seed `hasBackgroundWork` from the Mac's snapshot before the first
            // registry tick reports an `activity`, and a badge beside an empty status column
            // would claim something about a tab this build cannot yet vouch for — the same
            // reasoning `SessionStatusGlyph`'s own `nil` branch is built on.
            if session.hasBackgroundWork, session.activity != nil {
                Image(systemName: "terminal.fill")
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.green)
                    // `SessionStatusGlyph.label` already says it — except when `session.apiError`
                    // is set: `label(for:)` REPLACES the base label with the error's own rather
                    // than appending the background clause to it, so this badge's own claim is
                    // silent in that one state. Deliberately left silent rather than un-hidden:
                    // the error is what a reader needs to hear, and restoring this badge's
                    // accessibility element would just add a second, uncaptioned green triangle
                    // to what VoiceOver reads for the row.
                    .accessibilityHidden(true)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(SessionSearchResults.highlighted(session.title, ranges: ranges))
                    .font(.system(.body, design: .monospaced))
                // `SessionStatusGlyph.waitingCaption(for:)`, not `session.waitingFor` directly:
                // the raw field bypasses `answerless` entirely, which is exactly the bug a
                // review caught here — the visible caption still said "input needed" while
                // VoiceOver (`glyph(_:label:)`'s `.accessibilityLabel`, sourced from
                // `SessionStatusGlyph.label`) already said "Still working (no response
                // needed)". Sharing the source is what keeps the two from disagreeing again.
                if let moving = SessionStatusGlyph.movingCaption(for: session) {
                    Text(moving).font(.caption).foregroundStyle(.secondary)
                } else if let waitingCaption = SessionStatusGlyph.waitingCaption(for: session) {
                    Text(waitingCaption).font(.caption).foregroundStyle(.orange)
                }
                if let swarm, let chip = SwarmStyle.chip(swarm) {
                    HStack(spacing: 4) {
                        Text(chip).font(.caption2.monospaced())
                        if swarm.contested {
                            Image(systemName: "lock.trianglebadge.exclamationmark").foregroundStyle(.orange)
                                .accessibilityLabel("contested")
                        }
                        if let marker = swarm.marker { Text(marker).font(.caption2).foregroundStyle(.secondary) }
                    }
                    .accessibilityElement(children: .contain)
                    .accessibilityIdentifier("swarm-row-chip")
                }
            }
            Spacer()
            SubagentCountBadge(session: session)
            if let cloud = session.cloud { CloudIcon(cloud: cloud, action: onCloud) }
        }
    }

    /// Only `.lost` dims the list. `.idle`/`.searching` are the normal shape of a cold launch
    /// or a fresh pairing — the fleet has simply never spoken yet, which is not the same
    /// as having gone quiet after being live, and dimming it would visually claim staleness
    /// that never happened.
    private var isStale: Bool {
        if case .lost = model.state { return true }
        return false
    }

    private var isConnected: Bool {
        if case .connected = model.state { return true }
        return false
    }

    @ViewBuilder
    private var connectionBanner: some View {
        switch model.state {
        case .connected:
            EmptyView()
        case .idle, .searching:
            // A fleet restored from disk is on screen before the Mac has said anything, so it
            // is labelled for what it is, exactly as the stale banner labels a dropped link.
            if model.isShowingCache, let lastLive = model.lastLive {
                Label(
                    "Connecting to \(model.macName)… showing what it said "
                        + "\(lastLive.formatted(.relative(presentation: .named))).",
                    systemImage: "antenna.radiowaves.left.and.right"
                )
                .font(.footnote)
                .foregroundStyle(.secondary)
            } else {
                Label("Connecting to \(model.macName)…", systemImage: "antenna.radiowaves.left.and.right")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        case .lost(let retryingIn):
            staleBanner(retryingIn: retryingIn)
        }
    }

    /// A disconnected fleet must look disconnected, and say what it's showing instead of
    /// current data. A list that keeps rendering the last thing it heard, indistinguishable
    /// from a live one, is the single most misleading thing this app could show.
    ///
    /// `.lost` is reachable straight from `.searching`, with no `.connected` in between — a
    /// Mac that never once answered still eventually times out into `.lost`. So the *primary*
    /// claim here, "showing what it last said", is gated on `model.lastLive` too, not only the
    /// timestamp sentence beneath it: a fleet that has never been live has nothing it "last
    /// said", and claiming otherwise was the whole bug this banner exists to not repeat.
    private func staleBanner(retryingIn: TimeInterval) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            if let lastLive = model.lastLive {
                Label(
                    "Not connected to \(model.macName) — showing what it last said.",
                    systemImage: "wifi.slash"
                )
                Text("Last live \(lastLive.formatted(.relative(presentation: .named))). "
                    + "Retrying in \(Int(retryingIn))s.")
            } else {
                Label(
                    "Couldn't reach \(model.macName). Retrying in \(Int(retryingIn))s.",
                    systemImage: "wifi.slash"
                )
            }
        }
        .font(.footnote)
        .foregroundStyle(.secondary)
    }

    private var emptyState: some View {
        Text("No sessions yet. Open a project in Flight Deck on \(model.macName) to see it here.")
            .font(.footnote)
            .foregroundStyle(.secondary)
    }
}
