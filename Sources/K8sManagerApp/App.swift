import SwiftUI
import AppKit

@main
struct K8sManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate
    @State private var session = AppSession()
    @State private var settings = AppSettings.shared

    var body: some Scene {
        WindowGroup("K8sManager") {
            ContentView()
                .environment(session)
                .environment(settings)
                .frame(minWidth: 1100, minHeight: 720)
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
        .commands {
            CommandGroup(after: .newItem) {
                Button("Reload Resources") {
                    Task { await session.store?.refreshResources() }
                }
                .keyboardShortcut("r", modifiers: .command)
            }
            CommandGroup(after: .toolbar) {
                Button("Command Palette") {
                    session.commandPaletteOpen = true
                }
                .keyboardShortcut("k", modifiers: .command)

                Divider()

                Button("Close Tab") {
                    if let id = session.store?.activeTabID {
                        session.store?.closeTab(id: id)
                    }
                }
                .keyboardShortcut("w", modifiers: .command)

                Button("Next Tab") {
                    session.store?.cycleTab(offset: 1)
                }
                .keyboardShortcut("]", modifiers: [.command, .shift])

                Button("Previous Tab") {
                    session.store?.cycleTab(offset: -1)
                }
                .keyboardShortcut("[", modifiers: [.command, .shift])
            }
        }

        // Popped-out tabs. SwiftUI calls this with a value of PoppedTabID
        // we passed to `openWindow(id:value:)`.
        WindowGroup(id: "popped-tab", for: PoppedTabID.self) { $id in
            if let id {
                PoppedTabView(id: id)
                    .environment(session)
                    .environment(settings)
            }
        }
        .windowStyle(.titleBar)
        .windowToolbarStyle(.unified(showsTitle: true))
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }
    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool { true }
}
