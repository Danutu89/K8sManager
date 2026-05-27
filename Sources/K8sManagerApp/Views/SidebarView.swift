import SwiftUI
import KubeClient

struct SidebarView: View {
    @Environment(ClusterStore.self) private var store
    @State private var search: String = ""

    private var grouped: [(String, [APIResource])] {
        let filtered = store.resources.filter { r in
            search.isEmpty ||
                r.name.lowercased().contains(search.lowercased()) ||
                r.kind.lowercased().contains(search.lowercased())
        }
        let dict = Dictionary(grouping: filtered, by: { $0.group.isEmpty ? "core/v1" : $0.groupVersion })
        return dict.sorted { $0.key < $1.key }.map { ($0.key, $0.value.sorted { $0.name < $1.name }) }
    }

    var body: some View {
        @Bindable var store = store

        VStack(spacing: 0) {
            TextField("Filter resources", text: $search)
                .textFieldStyle(.roundedBorder)
                .padding(8)

            List(selection: Binding(
                get: { store.selectedResourceKey },
                set: { key in
                    if let key, let r = store.resources.first(where: { gvrKey($0) == key }) {
                        store.select(resource: r)
                    }
                }
            )) {
                Section {
                    Button {
                        store.openClusterOverviewTab()
                    } label: {
                        Label("Cluster overview", systemImage: "rectangle.3.group.bubble")
                            .foregroundStyle(.tint)
                    }
                    .buttonStyle(.plain)
                }
                if !store.pinned.isEmpty {
                    Section("Pinned") {
                        ForEach(store.pinned) { ref in
                            objectRow(ref: ref, pinned: true)
                        }
                    }
                }
                if !store.recent.isEmpty {
                    Section("Recent") {
                        ForEach(store.recent.prefix(8)) { ref in
                            objectRow(ref: ref, pinned: false)
                        }
                    }
                }
                ForEach(grouped, id: \.0) { groupName, list in
                    Section(groupName) {
                        ForEach(list, id: \.self) { r in
                            Label {
                                Text(r.name)
                            } icon: {
                                Image(systemName: iconFor(resource: r))
                                    .foregroundStyle(.secondary)
                            }
                            .tag(gvrKey(r))
                        }
                    }
                }
            }
            .listStyle(.sidebar)

            Divider()
            HStack(spacing: 6) {
                Image(systemName: "info.circle").foregroundStyle(.secondary)
                Text(store.status)
                    .font(.caption).foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(8)
        }
        .frame(minWidth: 240)
    }

    @ViewBuilder
    private func objectRow(ref: ObjectRef, pinned: Bool) -> some View {
        HStack(spacing: 6) {
            Image(systemName: iconFor(kind: ref.kind))
                .foregroundStyle(.secondary)
                .frame(width: 14)
            VStack(alignment: .leading, spacing: 0) {
                Text(ref.name)
                    .font(.system(.callout))
                    .lineLimit(1)
                Text("\(ref.kind) · \(ref.namespace ?? "cluster")")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }
            Spacer()
            if pinned {
                Image(systemName: "pin.fill")
                    .font(.system(size: 9))
                    .foregroundStyle(.tertiary)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) { store.open(ref, preview: false) }
        .onTapGesture(count: 1) { store.open(ref, preview: true) }
        .contextMenu {
            Button(store.isPinned(ref) ? "Unpin" : "Pin") { store.togglePin(ref) }
            Button("Open in new tab") { store.open(ref, preview: false) }
        }
    }

    private func iconFor(kind: String) -> String {
        switch kind {
        case "Pod": return "shippingbox"
        case "Deployment", "StatefulSet", "ReplicaSet", "DaemonSet": return "square.stack.3d.up"
        case "Service": return "network"
        case "Ingress": return "globe"
        case "ConfigMap": return "doc.text"
        case "Secret": return "lock"
        case "Node": return "server.rack"
        case "Namespace": return "folder"
        case "Job", "CronJob": return "clock"
        default: return "doc"
        }
    }

    private func iconFor(resource r: APIResource) -> String {
        switch r.name {
        case "pods": return "shippingbox"
        case "deployments", "replicasets", "statefulsets", "daemonsets": return "square.stack.3d.up"
        case "services": return "network"
        case "ingresses": return "globe"
        case "configmaps": return "doc.text"
        case "secrets": return "lock"
        case "nodes": return "server.rack"
        case "namespaces": return "folder"
        case "events": return "bell"
        case "persistentvolumes", "persistentvolumeclaims": return "externaldrive"
        case "jobs", "cronjobs": return "clock"
        default: return r.group.contains(".") ? "puzzlepiece.extension" : "doc"
        }
    }
}
