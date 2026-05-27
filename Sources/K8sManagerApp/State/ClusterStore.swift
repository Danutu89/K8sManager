import Foundation
import Observation
import KubeClient

/// Per-cluster live state. One per connected cluster. Held by AppSession so
/// switching contexts and switching back restores tabs, namespaces, etc.
@Observable
@MainActor
final class ClusterStore {
    let client: KubeClient

    // MARK: - Cluster contents

    var resources: [APIResource] = []
    var objects: [String: [KubernetesObject]] = [:]
    var namespaces: [String] = []
    var status: String = "Connecting…"

    // Live resource-usage from metrics-server. Refreshed every ~10 s by a
    // background loop while the cluster is connected.
    var nodeMetrics: [String: NodeMetric] = [:]      // name -> metric
    var podMetrics: [String: PodMetric] = [:]        // "ns/name" -> metric
    var metricsServerAvailable: Bool = true

    // Optional historical metrics endpoint (Lens / kube-prometheus-stack).
    var prometheus: PrometheusClient?

    // MARK: - Sidebar selection

    var selectedResourceKey: String?

    // MARK: - Filters (persisted)

    var selectedNamespaces: Set<String> = [] {
        didSet { persist() }
    }
    var nameFilter: String = ""

    // MARK: - Tabs

    var tabs: [TabSession] = []
    var activeTabID: UUID?

    // MARK: - Workspace (pinned, recent)

    var pinned: [ObjectRef] = []
    var recent: [ObjectRef] = []

    // MARK: - Internals

    private var watchTasks: [String: Task<Void, Never>] = [:]
    private var metricsTask: Task<Void, Never>?

    init(client: KubeClient) {
        self.client = client
        let saved = WorkspaceStore.load(context: client.contextName)
        self.pinned = saved.pinned
        self.recent = saved.recent
        self.selectedNamespaces = Set(saved.namespaces)
    }

    func bootstrap() async {
        status = "Discovering resources…"
        do {
            async let discovered = client.discoverAllResources()
            async let nsObjects = client.list(group: "", version: "v1", plural: "namespaces")
            self.resources = try await discovered
            self.namespaces = try await nsObjects.items.compactMap { $0.name }.sorted()
            self.status = "Connected · \(resources.count) resource types"

            // Always keep these in our cache — the cluster overview, the node
            // drain action, and the "this pod is on node X" widget all rely
            // on having a fresh nodes/pods list regardless of the sidebar.
            ensureWatchingEssentialResources()

            if let pods = resources.first(where: { $0.group == "" && $0.name == "pods" }) {
                select(resource: pods)
            } else if let first = resources.first {
                select(resource: first)
            }
        } catch {
            self.status = "Failed: \(error)"
        }
        startMetricsLoop()
        await discoverPrometheus()
    }

    /// Start (or keep alive) watches for cluster-wide essentials. Idempotent.
    private func ensureWatchingEssentialResources() {
        let wanted: [(group: String, name: String)] = [
            ("", "nodes"),
            ("", "pods"),
            ("", "namespaces"),
            ("apps", "deployments"),
        ]
        for w in wanted {
            if let r = resources.first(where: { $0.group == w.group && $0.name == w.name }) {
                ensureWatching(resource: r)
            }
        }
    }

    // MARK: - Metrics

    private func startMetricsLoop() {
        metricsTask?.cancel()
        metricsTask = Task<Void, Never> { [weak self] in
            while !Task.isCancelled {
                await self?.refreshMetricsOnce()
                let seconds = max(2, AppSettings.shared.metricsRefreshSeconds)
                try? await Task.sleep(nanoseconds: UInt64(seconds) * 1_000_000_000)
            }
        }
    }

    func refreshMetricsOnce() async {
        do {
            let nodes = try await client.nodeMetrics()
            let pods = try await client.podMetrics()
            self.nodeMetrics = Dictionary(uniqueKeysWithValues: nodes.map { ($0.name, $0) })
            self.podMetrics = Dictionary(uniqueKeysWithValues:
                pods.map { ("\($0.namespace)/\($0.name)", $0) })
            self.metricsServerAvailable = true
        } catch {
            // metrics-server may be missing on some clusters — degrade gracefully.
            self.metricsServerAvailable = false
        }
    }

    private func discoverPrometheus() async {
        self.prometheus = await client.discoverPrometheus()
    }

    // MARK: - Conveniences for views

    func cpu(forNode name: String) -> NodeMetric? { nodeMetrics[name] }
    func metric(forPod namespace: String?, name: String) -> PodMetric? {
        guard let ns = namespace else { return nil }
        return podMetrics["\(ns)/\(name)"]
    }

    func refreshResources() async {
        await bootstrap()
    }

    // MARK: - Sidebar resource selection / watch lifecycle

    func select(resource: APIResource) {
        let key = gvrKey(resource)
        selectedResourceKey = key
        if objects[key] == nil {
            objects[key] = []
            startWatch(for: resource)
        }
    }

    /// Selectively bring up a watch for any resource (used when opening a tab
    /// for an object whose resource type isn't the currently-selected one).
    func ensureWatching(resource: APIResource) {
        let key = gvrKey(resource)
        if objects[key] == nil {
            objects[key] = []
            startWatch(for: resource)
        }
    }

    func currentResource() -> APIResource? {
        guard let key = selectedResourceKey else { return nil }
        return resources.first(where: { gvrKey($0) == key })
    }

    func currentObjects() -> [KubernetesObject] {
        guard let key = selectedResourceKey else { return [] }
        let all = objects[key] ?? []
        return all.filter { obj in
            if !selectedNamespaces.isEmpty {
                if let ns = obj.namespace { if !selectedNamespaces.contains(ns) { return false } }
            }
            if !nameFilter.isEmpty {
                guard let n = obj.name?.lowercased() else { return false }
                if !n.contains(nameFilter.lowercased()) { return false }
            }
            return true
        }.sorted { ($0.name ?? "") < ($1.name ?? "") }
    }

    // MARK: - Watches

    private func startWatch(for resource: APIResource) {
        let key = gvrKey(resource)
        watchTasks[key]?.cancel()

        let task = Task<Void, Never> { [weak self] in
            guard let self else { return }
            if let initial = try? await self.client.list(
                group: resource.group, version: resource.version, plural: resource.name) {
                await MainActor.run {
                    self.objects[key] = initial.items
                }
            }
            let stream = self.client.watchWithReconnect(
                group: resource.group, version: resource.version, plural: resource.name,
                startingResourceVersion: nil)
            do {
                for try await event in stream {
                    if Task.isCancelled { break }
                    await MainActor.run { self.apply(event, key: key) }
                }
            } catch { /* reconnect logic already handles it */ }
        }
        watchTasks[key] = task
    }

    private func apply(_ event: WatchEvent, key: String) {
        var list = objects[key] ?? []
        let uid = event.object.uid
        switch event.type {
        case .added, .modified:
            if let uid, let idx = list.firstIndex(where: { $0.uid == uid }) {
                list[idx] = event.object
            } else {
                list.append(event.object)
            }
        case .deleted:
            if let uid {
                list.removeAll(where: { $0.uid == uid })
            }
            // Mark any open tabs for this object as "underlying deleted."
            if let name = event.object.name {
                for tab in tabs where
                    tab.namespace == event.object.namespace &&
                    tab.name == name &&
                    gvrKey(tab.resource) == key {
                    tab.underlyingDeleted = true
                }
            }
        case .bookmark, .error:
            return
        }
        objects[key] = list
    }

    // MARK: - Tabs

    /// Open a tab for an object. `preview = true` means single-click — replaces
    /// any existing preview tab. `preview = false` always appends a new tab.
    @discardableResult
    func openTab(
        resource: APIResource,
        namespace: String?,
        name: String,
        kind: String,
        view: TabView = .yaml,
        preview: Bool = false,
        activate: Bool = true
    ) -> TabSession {
        ensureWatching(resource: resource)

        // If a tab for this exact (gvr, ns, name) already exists, just switch
        // to it (and pin it if user asked for pinned mode).
        if let existing = tabs.first(where: {
            gvrKey($0.resource) == gvrKey(resource) &&
            $0.namespace == namespace && $0.name == name
        }) {
            if !preview { existing.isPreview = false }
            existing.view = view
            if activate { activeTabID = existing.id }
            trackRecent(resource: resource, namespace: namespace, name: name, kind: kind)
            return existing
        }

        let tab = TabSession(
            store: self,
            resource: resource,
            namespace: namespace,
            name: name,
            kind: kind,
            view: view,
            isPreview: preview)

        // Replace existing preview tab if we're opening another preview.
        if preview, let idx = tabs.firstIndex(where: { $0.isPreview }) {
            Task { await tabs[idx].teardown() }
            tabs[idx] = tab
        } else {
            tabs.append(tab)
        }
        if activate { activeTabID = tab.id }
        trackRecent(resource: resource, namespace: namespace, name: name, kind: kind)
        return tab
    }

    func openTab(for object: KubernetesObject, resource: APIResource, view: TabView = .yaml, preview: Bool = false, activate: Bool = true) {
        guard let name = object.name else { return }
        openTab(
            resource: resource,
            namespace: object.namespace,
            name: name,
            kind: object.kind ?? resource.kind,
            view: view,
            preview: preview,
            activate: activate)
    }

    func closeTab(id: UUID) {
        guard let idx = tabs.firstIndex(where: { $0.id == id }) else { return }
        let tab = tabs[idx]
        Task { await tab.teardown() }
        tabs.remove(at: idx)
        // Move activation to a neighbour if needed.
        if activeTabID == id {
            if tabs.isEmpty {
                activeTabID = nil
            } else {
                activeTabID = tabs[min(idx, tabs.count - 1)].id
            }
        }
    }

    func promote(tab: TabSession) {
        tab.isPreview = false
    }

    var activeTab: TabSession? {
        guard let id = activeTabID else { return nil }
        return tabs.first(where: { $0.id == id })
    }

    func cycleTab(offset: Int) {
        guard !tabs.isEmpty else { return }
        let currentIdx = tabs.firstIndex(where: { $0.id == activeTabID }) ?? 0
        let next = (currentIdx + offset + tabs.count) % tabs.count
        activeTabID = tabs[next].id
    }

    // MARK: - Pinned + recent

    func isPinned(_ ref: ObjectRef) -> Bool {
        pinned.contains { $0.id == ref.id }
    }

    func togglePin(_ ref: ObjectRef) {
        if let idx = pinned.firstIndex(where: { $0.id == ref.id }) {
            pinned.remove(at: idx)
        } else {
            pinned.append(ref)
        }
        persist()
    }

    private func trackRecent(resource: APIResource, namespace: String?, name: String, kind: String) {
        let ref = ObjectRef(
            group: resource.group, version: resource.version, plural: resource.name,
            kind: kind, namespace: namespace, name: name)
        recent.removeAll(where: { $0.id == ref.id })
        recent.insert(ref, at: 0)
        if recent.count > WorkspaceState.recentLimit {
            recent.removeLast(recent.count - WorkspaceState.recentLimit)
        }
        persist()
    }

    /// Open a saved object reference (from pinned/recent). Looks up the
    /// APIResource by GVR.
    func open(_ ref: ObjectRef, preview: Bool = false) {
        guard let resource = resources.first(where: {
            $0.group == ref.group && $0.version == ref.version && $0.name == ref.plural
        }) else {
            status = "Resource \(ref.group)/\(ref.version)/\(ref.plural) not in cluster"
            return
        }
        openTab(resource: resource, namespace: ref.namespace, name: ref.name,
                kind: ref.kind, view: .yaml, preview: preview)
    }

    // MARK: - Mutations

    func deleteObject(_ obj: KubernetesObject) async {
        guard let resource = currentResource(), let name = obj.name else { return }
        do {
            try await client.delete(
                group: resource.group, version: resource.version, plural: resource.name,
                namespace: obj.namespace, name: name)
        } catch {
            status = "Delete failed: \(error)"
        }
    }

    // MARK: - Persistence

    private func persist() {
        let state = WorkspaceState(
            pinned: pinned,
            recent: recent,
            namespaces: Array(selectedNamespaces).sorted())
        WorkspaceStore.save(state, for: client.contextName)
    }

    // MARK: - Shutdown

    func tearDown() async {
        metricsTask?.cancel()
        metricsTask = nil
        for (_, t) in watchTasks { t.cancel() }
        watchTasks.removeAll()
        for tab in tabs { await tab.teardown() }
        tabs.removeAll()
        try? await client.shutdown()
    }

    // MARK: - Cluster overview tab

    /// Opens (or activates) the cluster overview tab — shows aggregate node
    /// usage, cluster info, recent warnings.
    func openClusterOverviewTab() {
        let res = APIResource(
            group: "_internal", version: "v1",
            name: "cluster", kind: "_ClusterOverview",
            namespaced: false, verbs: [])
        openTab(
            resource: res, namespace: nil,
            name: client.contextName, kind: "_ClusterOverview",
            view: .yaml, preview: false, activate: true)
    }
}

func gvrKey(_ r: APIResource) -> String {
    "\(r.group)/\(r.version)/\(r.name)"
}
