import SwiftUI
import KubeClient

/// Right pane: tab strip on top, active tab's content below.
struct DetailHostView: View {
    @Environment(ClusterStore.self) private var store

    var body: some View {
        VStack(spacing: 0) {
            if !store.tabs.isEmpty {
                TabStripView()
            }
            Group {
                if let active = store.activeTab {
                    TabContentView(tab: active)
                        .id(active.id)
                } else {
                    ContentUnavailableView(
                        "No tabs open",
                        systemImage: "rectangle.stack",
                        description: Text("Pick something from the list — single click previews, double-click pins it."))
                }
            }
        }
        .frame(minWidth: 480)
    }
}
