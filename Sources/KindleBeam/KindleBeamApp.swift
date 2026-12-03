import SwiftUI
import AppKit

@main
struct KindleBeamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model: AppModel

    init() {
        // CLI mode must be decided before any AppModel work (watchers, probes) starts.
        if let code = CLI.runIfRequested() {
            exit(code)
        }
        Paths.ensureDirectories()
        _model = StateObject(wrappedValue: AppModel())
    }

    var body: some Scene {
        WindowGroup("KindleBeam") {
            ContentView()
                .environmentObject(model)
        }
        .defaultSize(width: 980, height: 780)
        .windowResizability(.contentMinSize)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Open Drop Folder") { model.openDropFolder() }
                    .keyboardShortcut("o", modifiers: [.command, .shift])
                Button("Sync Configs & Fonts Wirelessly") { model.syncPayload() }
                    .keyboardShortcut("s", modifiers: [.command, .shift])
                    .disabled(model.isSyncingPayload)
            }
        }

        // Qualified: this module has its own `Settings` model type.
        SwiftUI.Settings {
            SettingsView()
                .environmentObject(model)
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
    }

    /// Keep watching the drop folder after the window is closed.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if !flag {
            for window in sender.windows { window.makeKeyAndOrderFront(nil) }
        }
        return true
    }
}
