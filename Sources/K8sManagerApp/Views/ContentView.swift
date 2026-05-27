import SwiftUI
import KubeClient

struct ContentView: View {
    @Environment(AppSession.self) private var session
    @State private var settingsOpen = false

    var body: some View {
        @Bindable var session = session

        ZStack {
            mainContent
            if session.commandPaletteOpen {
                Color.black.opacity(0.25).ignoresSafeArea()
                    .onTapGesture { session.commandPaletteOpen = false }
                    .transition(.opacity)
                CommandPaletteView(onClose: { session.commandPaletteOpen = false })
                    .frame(maxHeight: .infinity, alignment: .top)
                    .padding(.top, 80)
                    .transition(.scale(scale: 0.97).combined(with: .opacity))
            }
        }
        .animation(.easeOut(duration: 0.12), value: session.commandPaletteOpen)
        .sheet(isPresented: $settingsOpen) {
            SettingsView()
        }
    }

    @ViewBuilder private var mainContent: some View {
        if let store = session.store {
            NavigationSplitView {
                SidebarView()
            } content: {
                ObjectListView()
            } detail: {
                DetailHostView()
            }
            .environment(store)
            .toolbar { toolbarContent }
        } else {
            VStack(spacing: 12) {
                ProgressView()
                Text(session.connectError ?? "Connecting…")
                    .foregroundStyle(.secondary).font(.callout)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .toolbar { toolbarContent }
        }
    }

    @ToolbarContentBuilder private var toolbarContent: some ToolbarContent {
        ToolbarItem(placement: .navigation) {
            ContextPicker()
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                session.commandPaletteOpen = true
            } label: {
                Label("Command…", systemImage: "command")
            }
            .help("Command palette (⌘K)")
        }
        ToolbarItem(placement: .primaryAction) {
            Button {
                settingsOpen = true
            } label: {
                Label("Settings", systemImage: "gear")
            }
            .help("Preferences")
            .keyboardShortcut(",", modifiers: .command)
        }
    }
}

struct ContextPicker: View {
    @Environment(AppSession.self) private var session

    var body: some View {
        Menu {
            ForEach(session.availableContexts, id: \.self) { ctx in
                Button(action: { session.connect(contextName: ctx) }) {
                    HStack {
                        Text(ctx)
                        if ctx == session.activeContextName {
                            Image(systemName: "checkmark")
                        }
                    }
                }
            }
        } label: {
            Label(session.store?.client.contextName ?? "No context", systemImage: "server.rack")
        }
    }
}
