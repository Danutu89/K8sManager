import SwiftUI
import KubeClient

/// Renders the active content of a tab. View kind comes from `tab.view`; the
/// underlying object is resolved live from the store, so watch updates flow
/// through to the editor / logs / etc.
struct TabContentView: View {
    let tab: TabSession
    @Environment(ClusterStore.self) private var store

    var body: some View {
        if tab.kind == "_ClusterOverview" {
            ClusterOverviewView(tab: tab)
        } else {
            VStack(spacing: 0) {
                header
                if let live = tab.liveObject {
                    ResourceActionsView(tab: tab, object: live)
                }
                Divider()
                viewPicker
                Divider()
                content
            }
        }
    }

    @ViewBuilder private var header: some View {
        let live = tab.liveObject
        HStack(spacing: 10) {
            Image(systemName: tab.kind == "Pod" ? "shippingbox" : "doc")
                .foregroundStyle(.tint)
            VStack(alignment: .leading) {
                Text(tab.name).font(.headline)
                Text("\(tab.kind) · \(tab.namespace ?? "cluster-scoped")")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if tab.underlyingDeleted {
                Label("Deleted on server", systemImage: "exclamationmark.triangle.fill")
                    .font(.caption)
                    .foregroundStyle(.orange)
            } else if live == nil {
                Label("Loading…", systemImage: "hourglass")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
    }

    @ViewBuilder private var viewPicker: some View {
        @Bindable var tab = tab
        Picker("View", selection: $tab.view) {
            Text("YAML").tag(TabView.yaml)
            Text("Describe").tag(TabView.describe)
            if hasDataTab { Text("Data").tag(TabView.data) }
            if isPod { Text("Logs").tag(TabView.logs) }
            if isPod { Text("Exec").tag(TabView.exec) }
            if hasMetricsTab { Text("Metrics").tag(TabView.metrics) }
        }
        .pickerStyle(.segmented)
        .padding(8)
    }

    @ViewBuilder private var content: some View {
        if let live = tab.liveObject {
            switch tab.view {
            case .yaml:
                YAMLView(tab: tab, object: live)
            case .describe:
                DescribeView(object: live)
            case .data:
                if hasDataTab {
                    DataEditorView(
                        tab: tab,
                        mode: tab.kind == "Secret" ? .secret : .configMap,
                        object: live)
                }
            case .logs:
                if isPod, let ns = tab.namespace {
                    PodLogsView(tab: tab, namespace: ns, pod: tab.name)
                }
            case .exec:
                if isPod, let ns = tab.namespace {
                    PodExecView(tab: tab, namespace: ns, pod: tab.name)
                }
            case .metrics:
                if hasMetricsTab {
                    MetricsTabView(tab: tab, mode: isPod ? .pod : .node)
                }
            }
        } else if tab.underlyingDeleted {
            ContentUnavailableView(
                "Object was deleted",
                systemImage: "trash.slash",
                description: Text("The watch reported this \(tab.kind) was removed. Close the tab or reopen if it returns."))
        } else {
            ContentUnavailableView(
                "Loading…",
                systemImage: "hourglass",
                description: Text("Waiting for \(tab.kind) \(tab.name)…"))
        }
    }

    private var isPod: Bool { tab.kind == "Pod" }
    private var isNode: Bool { tab.kind == "Node" }
    private var hasDataTab: Bool { tab.kind == "Secret" || tab.kind == "ConfigMap" }
    private var hasMetricsTab: Bool { isPod || isNode }
}
