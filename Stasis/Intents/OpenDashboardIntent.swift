import AppIntents
import Foundation

nonisolated enum StasisWindow: String, AppEnum {
    case dashboard, settings

    static let typeDisplayRepresentation = TypeDisplayRepresentation(name: "Window")
    static let caseDisplayRepresentations: [StasisWindow: DisplayRepresentation] = [
        .dashboard: "Dashboard",
        .settings: "Settings",
    ]
}

struct OpenDashboardIntent: AppIntent {
    static let title: LocalizedStringResource = "Open Stasis Dashboard"
    static let description = IntentDescription("Open the Stasis Dashboard / Settings window.")
    static let openAppWhenRun: Bool = true

    @Parameter(title: "Window", default: .dashboard)
    var destination: StasisWindow

    @MainActor
    func perform() async throws -> some IntentResult & ReturnsValue<String> {
        guard let appDelegate = AppDelegate.shared,
              await appDelegate.ensureServicesReady() != nil
        else {
            throw CustomIntentError.stasisNotReady
        }

        let message: String
        switch destination {
        case .dashboard:
            appDelegate.showDashboardWindow()
            message = String(localized: "Stasis Dashboard opened.")
        case .settings:
            appDelegate.showSettingsWindow()
            message = String(localized: "Stasis Settings opened.")
        }
        return .result(value: message, dialog: "\(message)")
    }
}
