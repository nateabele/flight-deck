import SwiftUI
import UIKit

/// Which orientations the app allows right now. The app is portrait everywhere but Flight
/// Control's plan view (`PlanOutlineScreen`, `PlanReaderScreen`), where a wide plan, with its
/// tables and long lines, reads better turned on its side. Info.plist lists landscape so the
/// system allows it at all, and `OrientationAppDelegate` answers with `mask`, which is portrait
/// unless a screen holding `.allowsLandscape()` is on screen.
///
/// Counted rather than a flag: pushing the reader over the outline shows one before the other
/// is gone, in either order, and the app may turn back to portrait only once neither is there.
@MainActor
final class OrientationGate {
    static let shared = OrientationGate()

    private(set) var holders = 0

    var mask: UIInterfaceOrientationMask { holders > 0 ? .allButUpsideDown : .portrait }

    func open() {
        holders += 1
        if holders == 1 { apply() }
    }

    func close() {
        guard holders > 0 else { return }
        holders -= 1
        if holders == 0 { apply() }
    }

    /// Tells every window scene the mask changed. On a close, a scene in landscape is also asked
    /// to turn back: without that it would stay sideways until the phone itself was turned.
    private func apply() {
        let mask = self.mask
        for case let scene as UIWindowScene in UIApplication.shared.connectedScenes {
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            if mask == .portrait, scene.interfaceOrientation != .portrait {
                scene.requestGeometryUpdate(.iOS(interfaceOrientations: .portrait)) { _ in }
            }
        }
    }
}

/// Answers the system's orientation question from `OrientationGate`.
final class OrientationAppDelegate: NSObject, UIApplicationDelegate {
    func application(_ application: UIApplication,
                     supportedInterfaceOrientationsFor window: UIWindow?) -> UIInterfaceOrientationMask {
        MainActor.assumeIsolated { OrientationGate.shared.mask }
    }
}

extension View {
    /// This screen may be turned to landscape while it is shown (`OrientationGate`).
    func allowsLandscape() -> some View {
        onAppear { OrientationGate.shared.open() }
            .onDisappear { OrientationGate.shared.close() }
    }
}
