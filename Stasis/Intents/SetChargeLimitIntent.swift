import AppIntents
import Foundation

struct SetChargeLimitIntent: AppIntent {
    static let title: LocalizedStringResource = "Set Charge Limit"
    static let description = IntentDescription("Set the maximum battery charging limit in Stasis.")
    static let openAppWhenRun: Bool = true

    @Parameter(
        title: "Limit (%)",
        description: "Charge limit",
        default: 80
    )
    var limit: Int

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let appDelegate = AppDelegate.shared,
              let (_, chargeManager, _, _) = await appDelegate.ensureServicesReady()
        else {
            throw CustomIntentError.stasisNotReady
        }

        let message = try chargeManager.requestChargeLimit(limit)
        return .result(value: message, dialog: "\(message)")
    }
}
