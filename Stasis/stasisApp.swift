import Defaults
import SwiftUI

@main
struct StasisApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate

    init() {
        if let code = Defaults[.appLanguage].code {
            UserDefaults.standard.set([code], forKey: "AppleLanguages")
        } else {
            UserDefaults.standard.removeObject(forKey: "AppleLanguages")
        }
    }

    var body: some Scene {
        Settings {
            EmptyView()
        }
        .commands {
            CommandGroup(replacing: .appSettings) {
                Button {
                    appDelegate.showDashboardWindow()
                } label: {
                    Label("Open Dashboard", systemImage: "gauge.with.dots.needle.bottom.50percent")
                }
                .keyboardShortcut("d", modifiers: .command)

                Button {
                    appDelegate.showSettingsWindow()
                } label: {
                    Label("Settings...", systemImage: "gearshape")
                }
                .keyboardShortcut(",", modifiers: .command)
            }
        }
    }
}
