import SwiftUI
import KubeClient

struct ObjectListView: View {
    @Environment(ClusterStore.self) private var store

    @State private var confirmDeleteFor: KubernetesObject?

    var body: some View {
        @Bindable var store = store

        VStack(spacing: 0) {
            // Filter / search row.
            HStack(spacing: 8) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Filter by name", text: $store.nameFilter)
                    .textFieldStyle(.plain)
            }
            .padding(8)

            // Multi-namespace chip strip.
            if !store.namespaces.isEmpty {
                NamespaceChipsView()
                    .padding(.horizontal, 8)
                    .padding(.bottom, 6)
            }

            Divider()

            let items = store.currentObjects()
            if items.isEmpty {
                ContentUnavailableView(
                    "No \(store.currentResource()?.kind ?? "objects")",
                    systemImage: "tray",
                    description: Text(store.currentResource()?.namespaced == true
                                      ? "Nothing matches the current filters."
                                      : "Cluster has none of this kind."))
            } else {
                let kind = store.currentResource()?.kind ?? ""
                Table(items) {
                    TableColumn("Name") { obj in
                        objectRow(obj)
                    }
                    TableColumn("Namespace") { obj in
                        Text(obj.namespace ?? "—").foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 140)
                    TableColumn("Status") { obj in
                        Text(statusOf(obj)).foregroundStyle(.secondary)
                    }
                    .width(min: 80, ideal: 120)
                    TableColumn("CPU") { obj in
                        Text(cpuLabel(obj, kind: kind))
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 60, ideal: 90)
                    TableColumn("Memory") { obj in
                        Text(memoryLabel(obj, kind: kind))
                            .font(.callout.monospaced())
                            .foregroundStyle(.secondary)
                    }
                    .width(min: 60, ideal: 100)
                    TableColumn("Age") { obj in
                        Text(ageOf(obj)).foregroundStyle(.secondary)
                    }
                    .width(min: 50, ideal: 80)
                }
            }
        }
        .frame(minWidth: 380)
        .alert("Delete \(confirmDeleteFor?.name ?? "")?",
               isPresented: Binding(
                get: { confirmDeleteFor != nil },
                set: { if !$0 { confirmDeleteFor = nil } })) {
            Button("Cancel", role: .cancel) { confirmDeleteFor = nil }
            Button("Delete", role: .destructive) {
                let target = confirmDeleteFor
                confirmDeleteFor = nil
                Task {
                    if let target { await store.deleteObject(target) }
                }
            }
        } message: {
            Text("This action cannot be undone.")
        }
    }

    @ViewBuilder
    private func objectRow(_ obj: KubernetesObject) -> some View {
        let resource = store.currentResource()
        HStack(spacing: 4) {
            Text(obj.name ?? "—").lineLimit(1)
            Spacer()
        }
        .contentShape(Rectangle())
        .onTapGesture(count: 2) {
            // Double-click → pinned tab.
            if let resource {
                store.openTab(for: obj, resource: resource, preview: false, activate: true)
            }
        }
        .onTapGesture(count: 1) {
            // Single click → preview tab (replaces any current preview).
            if let resource {
                store.openTab(for: obj, resource: resource, preview: true, activate: true)
            }
        }
        .simultaneousGesture(
            // ⌘+click → background pinned tab without activating.
            TapGesture().modifiers(.command).onEnded {
                if let resource {
                    store.openTab(for: obj, resource: resource, preview: false, activate: false)
                }
            }
        )
        .contextMenu {
            if let resource {
                Button("Open YAML") { store.openTab(for: obj, resource: resource, view: .yaml, preview: false) }
                if obj.kind == "Pod" {
                    Button("Open Logs") { store.openTab(for: obj, resource: resource, view: .logs, preview: false) }
                    Button("Open Exec") { store.openTab(for: obj, resource: resource, view: .exec, preview: false) }
                }
                if obj.kind == "Secret" || obj.kind == "ConfigMap" {
                    Button("Open Data") { store.openTab(for: obj, resource: resource, view: .data, preview: false) }
                }
                Divider()
                let ref = ObjectRef.make(resource: resource, object: obj)
                Button(store.isPinned(ref) ? "Unpin" : "Pin") {
                    store.togglePin(ref)
                }
                Button("Copy Name") {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(obj.name ?? "", forType: .string)
                }
                Divider()
                Button("Delete…", role: .destructive) {
                    confirmDeleteFor = obj
                }
            }
        }
    }

    private func statusOf(_ obj: KubernetesObject) -> String {
        if let phase = obj.raw["status"]?["phase"]?.stringValue {
            if let containers = obj.raw["status"]?["containerStatuses"]?.arrayValue {
                if let waitingReason = containers.compactMap({
                    $0["state"]?["waiting"]?["reason"]?.stringValue
                }).first {
                    return waitingReason
                }
                if let terminatedReason = containers.compactMap({
                    $0["state"]?["terminated"]?["reason"]?.stringValue
                }).first, terminatedReason != "Completed" {
                    return terminatedReason
                }
            }
            return phase
        }
        if let ready = obj.raw["status"]?["readyReplicas"]?.intValue,
           let desired = obj.raw["status"]?["replicas"]?.intValue {
            return "\(ready)/\(desired)"
        }
        if let ready = obj.raw["status"]?["numberReady"]?.intValue,
           let desired = obj.raw["status"]?["desiredNumberScheduled"]?.intValue {
            return "\(ready)/\(desired)"
        }
        return ""
    }

    private func cpuLabel(_ obj: KubernetesObject, kind: String) -> String {
        switch kind {
        case "Pod":
            guard let m = store.metric(forPod: obj.namespace, name: obj.name ?? "") else { return "—" }
            return Fmt.cores(m.totalCpuCores)
        case "Node":
            guard let name = obj.name, let m = store.nodeMetrics[name] else { return "—" }
            return Fmt.cores(m.cpuCores)
        default:
            return ""
        }
    }

    private func memoryLabel(_ obj: KubernetesObject, kind: String) -> String {
        switch kind {
        case "Pod":
            guard let m = store.metric(forPod: obj.namespace, name: obj.name ?? "") else { return "—" }
            return Fmt.bytes(m.totalMemoryBytes)
        case "Node":
            guard let name = obj.name, let m = store.nodeMetrics[name] else { return "—" }
            return Fmt.bytes(m.memoryBytes)
        default:
            return ""
        }
    }

    private func ageOf(_ obj: KubernetesObject) -> String {
        guard let stamp = obj.creationTimestamp,
              let date = isoFormatter.date(from: stamp) else { return "—" }
        let secs = Int(Date().timeIntervalSince(date))
        if secs < 60 { return "\(secs)s" }
        if secs < 3600 { return "\(secs / 60)m" }
        if secs < 86400 { return "\(secs / 3600)h" }
        return "\(secs / 86400)d"
    }
}

private let isoFormatter: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

// MARK: - Namespace chips

struct NamespaceChipsView: View {
    @Environment(ClusterStore.self) private var store
    @State private var pickerOpen = false

    var body: some View {
        @Bindable var store = store

        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 6) {
                // "All" chip — active when no namespaces are selected.
                Button {
                    store.selectedNamespaces.removeAll()
                } label: {
                    Text(store.selectedNamespaces.isEmpty ? "All namespaces" : "All")
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(
                            store.selectedNamespaces.isEmpty
                                ? Color.accentColor.opacity(0.18)
                                : Color.secondary.opacity(0.10)))
                        .overlay(Capsule().strokeBorder(
                            store.selectedNamespaces.isEmpty ? Color.accentColor.opacity(0.55) : .clear,
                            lineWidth: 1))
                }
                .buttonStyle(.plain)

                // Selected namespaces (with × to remove)
                ForEach(Array(store.selectedNamespaces).sorted(), id: \.self) { ns in
                    HStack(spacing: 4) {
                        Text(ns).font(.caption)
                        Button {
                            store.selectedNamespaces.remove(ns)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 8, weight: .bold))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.horizontal, 8).padding(.vertical, 3)
                    .background(Capsule().fill(Color.accentColor.opacity(0.18)))
                    .overlay(Capsule().strokeBorder(Color.accentColor.opacity(0.55), lineWidth: 1))
                }

                // Add button — searchable picker
                Button {
                    pickerOpen = true
                } label: {
                    Label("Filter…", systemImage: "plus")
                        .font(.caption)
                        .padding(.horizontal, 8).padding(.vertical, 3)
                        .background(Capsule().fill(Color.secondary.opacity(0.10)))
                }
                .buttonStyle(.plain)
                .popover(isPresented: $pickerOpen, arrowEdge: .bottom) {
                    NamespacePickerPopover()
                        .environment(store)
                }
            }
        }
    }
}

struct NamespacePickerPopover: View {
    @Environment(ClusterStore.self) private var store
    @State private var query: String = ""
    @FocusState private var queryFocused: Bool

    private var filtered: [String] {
        let q = query.lowercased().trimmingCharacters(in: .whitespaces)
        if q.isEmpty { return store.namespaces }
        return store.namespaces.filter { $0.lowercased().contains(q) }
    }

    var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search namespaces", text: $query)
                    .textFieldStyle(.plain)
                    .focused($queryFocused)
            }
            .padding(8)
            Divider()

            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if filtered.isEmpty {
                        Text("No matches")
                            .foregroundStyle(.secondary)
                            .padding(12)
                    } else {
                        ForEach(filtered, id: \.self) { ns in
                            Button {
                                toggle(ns)
                            } label: {
                                HStack {
                                    Image(systemName: store.selectedNamespaces.contains(ns) ? "checkmark.square.fill" : "square")
                                        .foregroundStyle(store.selectedNamespaces.contains(ns) ? Color.accentColor : .secondary)
                                    Text(ns)
                                    Spacer()
                                }
                                .padding(.horizontal, 10).padding(.vertical, 5)
                                .contentShape(Rectangle())
                            }
                            .buttonStyle(.plain)
                        }
                    }
                }
            }
            .frame(maxHeight: 320)

            if !store.selectedNamespaces.isEmpty {
                Divider()
                HStack {
                    Text("\(store.selectedNamespaces.count) selected")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    Spacer()
                    Button("Clear") {
                        store.selectedNamespaces.removeAll()
                    }
                    .buttonStyle(.borderless)
                    .controlSize(.small)
                }
                .padding(.horizontal, 10).padding(.vertical, 6)
            }
        }
        .frame(width: 280)
        .onAppear { queryFocused = true }
    }

    private func toggle(_ ns: String) {
        if store.selectedNamespaces.contains(ns) {
            store.selectedNamespaces.remove(ns)
        } else {
            store.selectedNamespaces.insert(ns)
        }
    }
}
