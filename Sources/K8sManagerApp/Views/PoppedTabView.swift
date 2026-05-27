import SwiftUI

/// Hosts a single popped-out tab in its own window. Looks the tab up via
/// (context name, tab UUID) — the same TabSession instance backs both the
/// main-window strip and this window, so terminal state, log buffers, and
/// YAML drafts are shared live.
struct PoppedTabView: View {
    let id: PoppedTabID
    @Environment(AppSession.self) private var session

    var body: some View {
        if let store = session.storesByContext[id.contextName],
           let tab = store.tabs.first(where: { $0.id == id.tabID }) {
            TabContentView(tab: tab)
                .environment(store)
                .frame(minWidth: 600, minHeight: 400)
                .navigationTitle("\(tab.name) — \(tab.view.label)")
        } else {
            ContentUnavailableView(
                "Tab unavailable",
                systemImage: "questionmark.app",
                description: Text("The tab was closed or the cluster disconnected."))
        }
    }
}
