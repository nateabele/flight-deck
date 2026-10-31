import Foundation
@main struct CanvasDeliveryHarness {
    @MainActor static func main() async {
        do {
            for (name, scenario) in CanvasDeliveryChecks.scenarios + CanvasDeliveryCodexChecks.scenarios + CanvasDeliveryIntakeChecks.scenarios { try await scenario(); print("PASS " + name) }
            print("CANVAS DELIVERY PASS: \((CanvasDeliveryChecks.scenarios.count + CanvasDeliveryCodexChecks.scenarios.count + CanvasDeliveryIntakeChecks.scenarios.count)) scenarios; Foundation only, fake transport; no agent")
        } catch { fputs("CANVAS DELIVERY FAIL: \(error)\n", stderr); exit(1) }
    }
}
