import AppKit
import Combine
import FleetKit
import IntakeKit
import SwiftUI

/// A Flight Control intake in the sidebar, heading the agent sessions its swarm runs here.
///
/// The same rules as `ProjectHeaderRow`, for the same reasons: nothing in the row takes a click, so
/// `List`'s drag still starts anywhere on it. `SidebarInputMonitor` decides what a click meant — in
/// the chevron zone (`SidebarClickIntent.chevronZoneWidth`, which this row's chevron column sits
/// inside) it toggles the group, anywhere else it opens the intake in its project's view.
///
/// Open, the row is the chevron, the intake's glyph tile (the phone's, `WireIntakeSummary.glyph`)
/// and its title. Closed, it also carries what its sessions would have said: how many, and the most
/// demanding status among them, as a closed project header does. The needs-you clipboard shows in
/// both states, so a closed group never hides that it waits on you.
struct IntakeGroupRow: View {
    @ObservedObject var store: SessionStore
    let intake: UUID
    let repo: Repo
    let sessions: [UUID]
    let isSidebarFocused: Bool

    @Environment(\.controlActiveState) private var controlActiveState
    @StateObject private var model = IntakeGroupRowModel()

    private var isCollapsed: Bool { store.isIntakeCollapsed(intake) }

    /// A selected session hidden in this closed group is drawn as selected here, the way Finder
    /// moves the selection to a folder you close around it.
    static func standsInForSelection(isCollapsed: Bool, sessions: [UUID], selectedSession: UUID?,
                                     selectedProject: UUID?) -> Bool {
        guard isCollapsed, selectedProject == nil, let selectedSession else { return false }
        return sessions.contains(selectedSession)
    }

    /// Selected two ways: it stands in for a selected session it hides, or its project's view has
    /// this intake selected in the Intakes list (`SessionStore.selectedIntakeRow(in:)`).
    private var isSelected: Bool {
        Self.standsInForSelection(isCollapsed: isCollapsed, sessions: sessions,
                                  selectedSession: store.selectedSessionID, selectedProject: store.selectedProjectID)
            || store.selectedIntakeRow(in: repo) == intake
    }

    var body: some View {
        let summary = store.intakeSummaryOverrides[intake] ?? model.summary
        HStack(spacing: 4) {
            ZStack(alignment: .leading) {
                Color.clear.frame(width: 16, height: 0)
                Image(systemName: "chevron.right")
                    .imageScale(.small)
                    .foregroundStyle(.secondary)
                    .rotationEffect(.degrees(isCollapsed ? 0 : 90))
                    .accessibilityHidden(true)
            }
            if let summary {
                IntakeGlyphTile(glyph: summary.glyph)
            }
            Text(summary?.title ?? "Intake")
                .fontWeight(.medium)
                .lineLimit(1)
                .truncationMode(.tail)
            Spacer(minLength: 4)
            if isCollapsed {
                Text("\(sessions.count)")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(.secondary)
                    .accessibilityHidden(true)
                SessionStatusIcon(status: store.collapsedStatus(forSessions: sessions))
            }
            if let summary, Self.needsYou(summary) {
                Image(systemName: "list.bullet.clipboard.fill")
                    .imageScale(.small)
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 4)
                    .padding(.vertical, 1)
                    .background(Capsule().fill(Color.orange.opacity(0.22)))
                    .help("This intake needs you")
                    .accessibilityHidden(true)
            }
        }
        .environment(\.backgroundProminence, isSelected && isSidebarFocused && controlActiveState == .key ? .increased : .standard)
        .listRowBackground(selectionHighlight)
        .contentShape(Rectangle())
        .animation(.easeInOut(duration: 0.22), value: isCollapsed)
        .onAppear { model.attach(service: store.intakeService, intake: intake) }
        .onChange(of: intake) { model.attach(service: store.intakeService, intake: intake) }
        .contextMenu {
            Button("Open Intake") { store.openIntake(intake, inProject: repo.id) }
            Button(isCollapsed ? "Expand" : "Collapse") {
                withAnimation(SessionSidebar.intakeDisclosure) { store.toggleIntakeCollapsed(intake) }
            }
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(accessibilityLabel(summary))
        .accessibilityIdentifier("intake-group-row")
    }

    static func needsYou(_ summary: WireIntakeSummary) -> Bool {
        summary.needsAttention || (summary.threadsNeedingYou ?? 0) > 0
    }

    private func accessibilityLabel(_ summary: WireIntakeSummary?) -> String {
        var parts = ["Intake \(summary?.title ?? "")",
                     "\(sessions.count) session\(sessions.count == 1 ? "" : "s")",
                     isCollapsed ? "collapsed" : "expanded"]
        if let summary, Self.needsYou(summary) { parts.append("needs you") }
        return parts.joined(separator: ", ")
    }

    @ViewBuilder private var selectionHighlight: some View {
        if isSelected {
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color(nsColor: isSidebarFocused && controlActiveState == .key
                    ? .selectedContentBackgroundColor
                    : .unemphasizedSelectedContentBackgroundColor))
                .padding(.horizontal, 10)
        }
    }
}

/// The intake's 16pt glyph tile: the phone's 26pt tile (`IntakeRow`) at sidebar size.
struct IntakeGlyphTile: View {
    let glyph: IntakeGlyph

    var body: some View {
        Image(systemName: glyph.symbol)
            .font(.system(size: 8.5, weight: .bold))
            .foregroundStyle(glyph.tone == .attention ? Color.black : Self.color(glyph.tone))
            .frame(width: 16, height: 16)
            .background(RoundedRectangle(cornerRadius: 4.5, style: .continuous).fill(
                glyph.tone == .attention ? AnyShapeStyle(Color.orange)
                    : glyph.tone == .quiet ? AnyShapeStyle(.quaternary)
                    : AnyShapeStyle(Self.color(glyph.tone).opacity(0.22))))
            .padding(.trailing, 2)
            .accessibilityHidden(true)
    }

    static func color(_ tone: IntakeTone) -> Color {
        switch tone {
        case .live: .accentColor
        case .attention: .orange
        case .failure: .red
        case .quiet: .secondary
        }
    }
}

/// Keeps one intake's `WireIntakeSummary` current and publishes only when it changes, as
/// `FlightControlSidebarModel` does for a project: `IntakeService` publishes on every tape write and
/// seat beat, and a row reading it in its own body would redraw on each.
@MainActor
final class IntakeGroupRowModel: ObservableObject {
    @Published private(set) var summary: WireIntakeSummary?
    private var service: IntakeService?
    private var intake: UUID?
    private var subscription: AnyCancellable?

    func attach(service: IntakeService, intake: UUID) {
        guard service !== self.service || intake != self.intake else { return }
        self.service = service
        self.intake = intake
        subscription = service.objectWillChange
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in self?.refresh() }
        refresh()
    }

    func refresh() {
        guard let service, let intake, let found = service.intake(intake) else {
            if summary != nil { summary = nil }
            return
        }
        let next = IntakeSummaryProjection.summary(
            found, tape: service.tapes[found.id], seats: nil, needsAttention: service.needsAttention(found),
            threadsNeedingYou: IntakeThreadProjection.needingYou(intake: found.id, service: service),
            status: service.displayStatus(found))
        if next != summary { summary = next }
    }
}
