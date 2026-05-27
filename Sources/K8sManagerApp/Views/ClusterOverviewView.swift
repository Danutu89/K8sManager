import SwiftUI
import KubeClient

/// Cluster-wide dashboard: capacity, usage, per-node breakdown, history.
struct ClusterOverviewView: View {
    let tab: TabSession
    @Environment(ClusterStore.self) private var store

    // Live history pulled from Prometheus (if available).
    @State private var cpuHistory: [MetricPoint] = []
    @State private var memHistory: [MetricPoint] = []
    @State private var loadingHistory = false
    @State private var promError: String?
    @State private var historyTask: Task<Void, Never>?

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                summaryCards
                if store.prometheus != nil {
                    historyCharts
                } else {
                    historyMissingNotice
                }
                nodeSection
                Spacer(minLength: 24)
            }
            .padding(16)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { startHistoryRefresh() }
        .onDisappear { historyTask?.cancel() }
    }

    // MARK: - Header summary

    private var totalCPURequested: Double {
        nodeList.reduce(0) { $0 + capacityCPU($1) }
    }
    private var totalCPUUsed: Double {
        store.nodeMetrics.values.reduce(0) { $0 + $1.cpuCores }
    }
    private var totalMemoryCapacity: Int64 {
        nodeList.reduce(0) { $0 + capacityMemory($1) }
    }
    private var totalMemoryUsed: Int64 {
        store.nodeMetrics.values.reduce(0) { $0 + $1.memoryBytes }
    }
    private var nodeList: [KubernetesObject] {
        store.objects[gvrKey(coreV1Resource(plural: "nodes"))] ?? []
    }
    private var podList: [KubernetesObject] {
        store.objects[gvrKey(coreV1Resource(plural: "pods"))] ?? []
    }

    @ViewBuilder private var summaryCards: some View {
        HStack(spacing: 12) {
            SummaryCard(
                title: "Nodes",
                value: "\(nodeList.count)",
                detail: nodeRoleBreakdown,
                icon: "server.rack",
                tint: .blue)
            SummaryCard(
                title: "CPU",
                value: cpuValueText,
                detail: cpuDetailText,
                icon: "cpu",
                tint: .indigo,
                progress: totalCPURequested > 0 ? totalCPUUsed / totalCPURequested : nil)
            SummaryCard(
                title: "Memory",
                value: memValueText,
                detail: memDetailText,
                icon: "memorychip",
                tint: .teal,
                progress: totalMemoryCapacity > 0
                    ? Double(totalMemoryUsed) / Double(totalMemoryCapacity) : nil)
            SummaryCard(
                title: "Pods",
                value: "\(runningPodCount) / \(podList.count)",
                detail: "running",
                icon: "shippingbox",
                tint: .orange)
        }
    }

    private var runningPodCount: Int {
        podList.filter { $0.raw["status"]?["phase"]?.stringValue == "Running" }.count
    }

    // MARK: - Card text helpers

    private var cpuValueText: String {
        if totalCPURequested > 0 {
            return "\(Fmt.cores(totalCPUUsed)) / \(Fmt.cores(totalCPURequested)) cores"
        }
        // Capacity unknown yet — just show what we have.
        return totalCPUUsed > 0
            ? "\(Fmt.cores(totalCPUUsed)) cores"
            : "—"
    }

    private var cpuDetailText: String {
        if totalCPURequested > 0 {
            return Fmt.percent(totalCPUUsed / totalCPURequested) + " used"
        }
        if nodeList.isEmpty { return "loading nodes…" }
        if !store.metricsServerAvailable { return "metrics-server unavailable" }
        return "—"
    }

    private var memValueText: String {
        if totalMemoryCapacity > 0 {
            return "\(Fmt.bytes(totalMemoryUsed)) / \(Fmt.bytes(totalMemoryCapacity))"
        }
        return totalMemoryUsed > 0 ? Fmt.bytes(totalMemoryUsed) : "—"
    }

    private var memDetailText: String {
        if totalMemoryCapacity > 0 {
            return Fmt.percent(Double(totalMemoryUsed) / Double(totalMemoryCapacity)) + " used"
        }
        if nodeList.isEmpty { return "loading nodes…" }
        if !store.metricsServerAvailable { return "metrics-server unavailable" }
        return "—"
    }

    private var nodeRoleBreakdown: String {
        let masters = nodeList.filter { isControlPlane($0) }.count
        let workers = nodeList.count - masters
        if masters == 0 { return "\(workers) worker" }
        return "\(masters) control · \(workers) worker"
    }

    // MARK: - History (Prometheus)

    @ViewBuilder private var historyCharts: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text("Last 30 minutes")
                    .font(.headline)
                Spacer()
                if loadingHistory {
                    ProgressView().controlSize(.small)
                }
                if let prom = store.prometheus {
                    Text("\(prom.namespace)/\(prom.service)")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }
            if let err = promError {
                Text(err)
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
                    .lineLimit(2)
            }
            HStack(spacing: 12) {
                Sparkline(
                    title: "Cluster CPU utilisation",
                    unit: "%",
                    points: cpuHistory,
                    color: .indigo,
                    yMax: 100)
                Sparkline(
                    title: "Cluster memory utilisation",
                    unit: "%",
                    points: memHistory,
                    color: .teal,
                    yMax: 100)
            }
        }
        .padding(12)
        .background(panelBackground)
    }

    @ViewBuilder private var historyMissingNotice: some View {
        Label("No Prometheus discovered — historical charts disabled. Live numbers come from metrics-server.",
              systemImage: "chart.bar.xaxis")
            .font(.caption)
            .foregroundStyle(.secondary)
            .padding(8)
    }

    // MARK: - Per-node section

    @ViewBuilder private var nodeSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("Nodes").font(.headline)
                Spacer()
                if !store.metricsServerAvailable {
                    Label("metrics-server unavailable", systemImage: "exclamationmark.triangle")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            VStack(spacing: 0) {
                if nodeList.isEmpty {
                    HStack(spacing: 6) {
                        ProgressView().controlSize(.small)
                        Text("Waiting for node watch to populate…")
                            .font(.caption).foregroundStyle(.secondary)
                    }
                    .padding(12)
                } else {
                    let sorted = nodeList.sorted { ($0.name ?? "") < ($1.name ?? "") }
                    ForEach(Array(sorted.enumerated()), id: \.element.id) { index, node in
                        NodeRow(node: node, metric: node.name.flatMap { store.nodeMetrics[$0] })
                        if index < sorted.count - 1 { Divider() }
                    }
                }
            }
            .padding(.vertical, 6)
            .background(panelBackground)
        }
    }

    private var panelBackground: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(Color(NSColor.controlBackgroundColor))
            .overlay(
                RoundedRectangle(cornerRadius: 8)
                    .strokeBorder(Color.secondary.opacity(0.15)))
    }

    // MARK: - History refresh

    private func startHistoryRefresh() {
        historyTask?.cancel()
        guard let prom = store.prometheus else { return }
        let cpuQ = #"100 * (1 - avg(rate(node_cpu_seconds_total{mode="idle"}[2m])))"#
        let memQ = #"100 * (sum(node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes) / sum(node_memory_MemTotal_bytes))"#
        historyTask = Task {
            while !Task.isCancelled {
                await refreshHistory(prom: prom, cpu: cpuQ, mem: memQ)
                try? await Task.sleep(nanoseconds: 30_000_000_000) // 30 s
            }
        }
    }

    private func refreshHistory(prom: PrometheusClient, cpu: String, mem: String) async {
        loadingHistory = true
        defer { loadingHistory = false }
        let end = Date()
        let start = end.addingTimeInterval(-30 * 60)
        do {
            async let cpuSeries = prom.queryRange(cpu, start: start, end: end, step: 30)
            async let memSeries = prom.queryRange(mem, start: start, end: end, step: 30)
            let cs = try await cpuSeries
            let ms = try await memSeries
            cpuHistory = cs.flatMap { $0.points }.map { MetricPoint(date: $0.timestamp, value: $0.value) }
            memHistory = ms.flatMap { $0.points }.map { MetricPoint(date: $0.timestamp, value: $0.value) }
            promError = nil
        } catch {
            promError = "\(error)"
        }
    }

    // MARK: - Helpers

    private func capacityCPU(_ node: KubernetesObject) -> Double {
        let s = node.raw["status"]?["capacity"]?["cpu"]?.stringValue
        return Double(s ?? "") ?? 0
    }
    private func capacityMemory(_ node: KubernetesObject) -> Int64 {
        let s = node.raw["status"]?["capacity"]?["memory"]?.stringValue
        return parseMemory(s) ?? 0
    }
    private func isControlPlane(_ node: KubernetesObject) -> Bool {
        let labels = node.raw["metadata"]?["labels"]?.objectValue ?? [:]
        return labels["node-role.kubernetes.io/control-plane"] != nil ||
               labels["node-role.kubernetes.io/master"] != nil
    }

    private func coreV1Resource(plural: String) -> APIResource {
        APIResource(group: "", version: "v1", name: plural, kind: "", namespaced: true, verbs: [])
    }
}

// MARK: - Summary card

private struct SummaryCard: View {
    let title: String
    let value: String
    let detail: String
    let icon: String
    let tint: Color
    var progress: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                Image(systemName: icon).foregroundStyle(tint)
                Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
            }
            Text(value)
                .font(.title3.monospacedDigit().weight(.semibold))
                .lineLimit(1)
                .minimumScaleFactor(0.7)
            if let p = progress {
                UsageBar(used: p, total: 1, tint: tint)
            }
            Text(detail).font(.caption2).foregroundStyle(.secondary)
        }
        .padding(10)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.15)))
    }
}

// MARK: - Node row

private struct NodeRow: View {
    let node: KubernetesObject
    let metric: NodeMetric?

    var body: some View {
        HStack(spacing: 8) {
            // Status dot
            Circle()
                .fill(statusColor)
                .frame(width: 8, height: 8)
            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(node.name ?? "—")
                        .font(.system(.callout).weight(.medium))
                    if isControlPlane {
                        Text("control-plane")
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.secondary.opacity(0.15), in: Capsule())
                    }
                    if isUnschedulable {
                        Text("cordoned")
                            .font(.caption2)
                            .padding(.horizontal, 5).padding(.vertical, 1)
                            .background(Color.orange.opacity(0.18), in: Capsule())
                            .foregroundStyle(.orange)
                    }
                }
                if let k = kubeletVersion {
                    Text(k).font(.caption2).foregroundStyle(.secondary)
                }
            }
            Spacer()

            VStack(alignment: .leading, spacing: 2) {
                Text("CPU \(cpuLabel)").font(.caption.monospaced()).foregroundStyle(.secondary)
                UsageBar(used: cpuUsedCores, total: cpuTotalCores, tint: .indigo)
                    .frame(width: 160)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text("MEM \(memLabel)").font(.caption.monospaced()).foregroundStyle(.secondary)
                UsageBar(used: Double(memUsed), total: Double(memTotal), tint: .teal)
                    .frame(width: 160)
            }
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
    }

    private var isControlPlane: Bool {
        let labels = node.raw["metadata"]?["labels"]?.objectValue ?? [:]
        return labels["node-role.kubernetes.io/control-plane"] != nil ||
               labels["node-role.kubernetes.io/master"] != nil
    }
    private var isUnschedulable: Bool {
        node.raw["spec"]?["unschedulable"]?.boolValue ?? false
    }
    private var kubeletVersion: String? {
        node.raw["status"]?["nodeInfo"]?["kubeletVersion"]?.stringValue
    }
    private var statusColor: Color {
        let conds = node.raw["status"]?["conditions"]?.arrayValue ?? []
        if let ready = conds.first(where: { $0["type"]?.stringValue == "Ready" }),
           ready["status"]?.stringValue == "True" {
            return .green
        }
        return .red
    }
    private var cpuTotalCores: Double {
        Double(node.raw["status"]?["capacity"]?["cpu"]?.stringValue ?? "") ?? 0
    }
    private var cpuUsedCores: Double { metric?.cpuCores ?? 0 }
    private var cpuLabel: String {
        "\(Fmt.cores(cpuUsedCores))/\(Fmt.cores(cpuTotalCores))"
    }
    private var memTotal: Int64 {
        parseMemory(node.raw["status"]?["capacity"]?["memory"]?.stringValue) ?? 0
    }
    private var memUsed: Int64 { metric?.memoryBytes ?? 0 }
    private var memLabel: String { "\(Fmt.bytes(memUsed))/\(Fmt.bytes(memTotal))" }
}
