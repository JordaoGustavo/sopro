import SwiftUI

@main
struct SoproApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        MenuBarExtra {
            MenuBarView()
                .environment(AppModel.shared)
        } label: {
            MenuBarLabel()
                .environment(AppModel.shared)
        }
        .menuBarExtraStyle(.window)
    }
}

private struct MenuBarLabel: View {
    @Environment(AppModel.self) private var model

    var body: some View {
        Image(systemName: model.menuIcon)
            .symbolRenderingMode(.hierarchical)
            .accessibilityLabel("Sopro")
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        if SettingsStore.shared.hasCompletedOnboarding {
            NSApp.setActivationPolicy(.accessory)
        }
        Task { @MainActor in
            await AppModel.shared.start()
        }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        Task { @MainActor in
            let model = AppModel.shared
            if SettingsStore.shared.hasCompletedOnboarding {
                model.revealPill()
            } else {
                model.presentOnboarding()
            }
        }
        return true
    }

    func applicationWillTerminate(_ notification: Notification) {
        GlobeKeyClaim.restore()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}
