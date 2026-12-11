import AppKit
import SwiftUI

@main
struct MTPdroidApp: App {
    @NSApplicationDelegateAdaptor private var delegate: AppDelegate
    @State private var model = BrowserModel()

    var body: some Scene {
        Window("MTPdroid", id: "browser") {
            ContentView(model: model)
                .frame(minWidth: 700, minHeight: 420)
                .task { await model.watchForPhone() }
        }
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        // Gives `swift run` a normal window, Dock icon and menu bar; inside MTPdroid.app this is already the case.
        NSApp.setActivationPolicy(.regular)
        NSApp.activate()
    }

    // Quitting when the window closes frees the phone for other apps.
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
