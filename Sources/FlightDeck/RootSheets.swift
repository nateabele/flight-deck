import SwiftUI

/// The sheets `RootView` puts over the window.
enum RootSheet: Hashable { case dependencies, swarmLaunch, accountPick, accountGuard, report, brief, firstRun }

/// Whose turn it is. A window shows one sheet at a time, and with several wanted SwiftUI shows the one
/// whose modifier is innermost, pushing out the one that is up: a bug report took the place of a
/// direction brief somebody was reading, and an account's sheet that of a half-written report. Here the
/// one that is up stays until it is answered, and the others follow in the order they were asked for.
///
/// Holds no sheet's content: that stays where it was, asked for and waiting, so none is lost.
@MainActor
final class RootSheets: ObservableObject {
    @Published private var asked: [RootSheet] = []
    var up: RootSheet? { asked.first }

    func ask(_ sheet: RootSheet, _ isWanted: Bool) {
        if !isWanted { asked.removeAll { $0 == sheet } } else if !asked.contains(sheet) { asked.append(sheet) }
    }
}

extension View {
    /// `.sheet(item:)` in its turn. Every sheet of the main window goes through this (`RootSheetsTests`).
    func sheet<Item: Identifiable>(_ name: RootSheet, in sheets: RootSheets, item: Binding<Item?>, onDismiss: (() -> Void)? = nil,
                                   @ViewBuilder content: @escaping (Item) -> some View) -> some View {
        modifier(SheetInTurn(name: name, sheets: sheets, item: item, onDismiss: onDismiss, sheet: content))
    }

    func sheet(_ name: RootSheet, in sheets: RootSheets, isPresented: Binding<Bool>, onDismiss: (() -> Void)? = nil,
               @ViewBuilder content: @escaping () -> some View) -> some View {
        sheet(name, in: sheets, item: Binding(get: { isPresented.wrappedValue ? Shown() : nil }, set: { isPresented.wrappedValue = $0 != nil }),
              onDismiss: onDismiss) { _ in content() }
    }
}

private struct Shown: Identifiable { let id = 0 }

private struct SheetInTurn<Item: Identifiable, Sheet: View>: ViewModifier {
    let name: RootSheet
    @ObservedObject var sheets: RootSheets
    @Binding var item: Item?
    let onDismiss: (() -> Void)?
    @ViewBuilder let sheet: (Item) -> Sheet

    func body(content: Content) -> some View {
        content
            // Only the sheet that is up is closed by SwiftUI. One that waits keeps what it was asked with.
            .sheet(item: Binding(get: { sheets.up == name ? item : nil }, set: { if sheets.up == name { item = $0 } }),
                   onDismiss: onDismiss, content: sheet)
            .onChange(of: item != nil, initial: true) { _, isWanted in sheets.ask(name, isWanted) }
    }
}
