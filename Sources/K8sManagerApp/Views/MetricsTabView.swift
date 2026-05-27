import SwiftUI
import Charts
import KubeClient

/// Per-resource historical metrics tab. Shown on pods, nodes, and (best-effort)
/// other workloads — sources data from the discovered Prometheus.
struct MetricsTabView: View {
    enum Mode { case pod, node, workload }

    let tab: TabSession
    let mode: Mode

    @Environment(ClusterStore.self) private var store
    @Environment(AppSettings.self) private var settings

    @State private var refreshTask: Task<Void, Never>?

    var body: some View {
        @Bindable var state = tab.metricsState

        VStack(alignment: .leading, spacing: 12) {
            toolbar(state: state)
                .padding(.horizontal, 12)
                .padding(.top, 8)

            if store.prometheus == nil {
                noPrometheusBanner
                    .padding(.horizontal, 12)
            } else {
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 12) {
                        chartGrid(state: state)
                        Spacer(minLength: 24)
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }
            }
        }
        .task {
            // Initialise default range on first show.
            if tab.metricsState.lastFetched == nil {
                tab.metricsState.rangeMinutes = settings.defaultRangeMinutes
            }
            startRefreshLoop()
        }
        .onDisappear {
            refreshTask?.cancel()
            refreshTask = nil
        }
    }

    // MARK: - Toolbar

    @ViewBuilder
    private func toolbar(state: MetricsTabState) -> some View {
        @Bindable var state = state
        HStack(spacing: 10) {
            Picker("", selection: $state.rangeMinutes) {
                Text("15m").tag(15)
                Text("30m").tag(30)
                Text("1h").tag(60)
                Text("3h").tag(180)
                Text("6h").tag(360)
                Text("12h").tag(720)
            }
            .pickerStyle(.segmented)
            .frame(width: 360)
            .onChange(of: state.rangeMinutes) { _, _ in
                Task { await refresh(force: true) }
            }

            Spacer()

            if state.loading { ProgressView().controlSize(.small) }
            if let last = state.lastFetched {
                Text("Updated \(last.formatted(date: .omitted, time: .standard))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.tertiary)
            }
            Button {
                Task { await refresh(force: true) }
            } label: {
                Label("Refresh", systemImage: "arrow.clockwise")
            }
            .controlSize(.small)

            if let err = state.error {
                Text(err)
                    .font(.caption.monospaced())
                    .foregroundStyle(.red)
                    .lineLimit(1)
                    .help(err)
            }
        }
    }

    // MARK: - Charts grid

    @ViewBuilder
    private func chartGrid(state: MetricsTabState) -> some View {
        let columns = [GridItem(.flexible()), GridItem(.flexible())]
        LazyVGrid(columns: columns, spacing: 12) {
            MetricChartCard(
                title: cpuTitle,
                series: state.cpuSeries,
                unit: cpuUnit,
                yFormat: cpuFormat,
                tint: .indigo)
            MetricChartCard(
                title: memTitle,
                series: state.memorySeries,
                unit: "bytes",
                yFormat: { Fmt.bytes(Int64($0)) },
                tint: .teal)
            switch mode {
            case .pod:
                MetricChartCard(
                    title: "Network RX",
                    series: state.networkRxSeries,
                    unit: "B/s",
                    yFormat: { "\(Fmt.bytes(Int64($0)))/s" },
                    tint: .blue)
                MetricChartCard(
                    title: "Network TX",
                    series: state.networkTxSeries,
                    unit: "B/s",
                    yFormat: { "\(Fmt.bytes(Int64($0)))/s" },
                    tint: .orange)
            case .node:
                MetricChartCard(
                    title: "Disk usage (rootfs)",
                    series: state.diskSeries,
                    unit: "bytes",
                    yFormat: { Fmt.bytes(Int64($0)) },
                    tint: .pink)
                MetricChartCard(
                    title: "Network RX",
                    series: state.networkRxSeries,
                    unit: "B/s",
                    yFormat: { "\(Fmt.bytes(Int64($0)))/s" },
                    tint: .blue)
            case .workload:
                EmptyView()
            }
        }
    }

    @ViewBuilder private var noPrometheusBanner: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("No Prometheus discovered in this cluster", systemImage: "chart.bar.xaxis")
                .font(.headline)
            Text("Historical charts need an in-cluster Prometheus reachable via the apiserver service proxy. The cluster overview tries common installs (`lens-metrics/prometheus`, `monitoring/prometheus-k8s`, etc.) — none of them responded `ready`.")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .padding()
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor))
                .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.secondary.opacity(0.15))))
    }

    // MARK: - Titles / formatters

    private var cpuTitle: String {
        switch mode {
        case .pod: return "CPU per container (cores)"
        case .node: return "CPU utilisation"
        case .workload: return "CPU"
        }
    }
    private var memTitle: String {
        switch mode {
        case .pod: return "Memory per container"
        case .node: return "Memory utilisation"
        case .workload: return "Memory"
        }
    }
    private var cpuUnit: String { mode == .node ? "%" : "cores" }
    private var cpuFormat: (Double) -> String {
        mode == .node ? { String(format: "%.0f%%", $0) } : { Fmt.cores($0) }
    }

    // MARK: - Refresh loop

    private func startRefreshLoop() {
        refreshTask?.cancel()
        refreshTask = Task {
            await refresh(force: true)
            while !Task.isCancelled {
                let s = max(5, AppSettings.shared.prometheusRefreshSeconds)
                try? await Task.sleep(nanoseconds: UInt64(s) * 1_000_000_000)
                if Task.isCancelled { break }
                await refresh(force: false)
            }
        }
    }

    private func refresh(force: Bool) async {
        guard let prom = store.prometheus else { return }
        let state = tab.metricsState
        state.loading = true
        defer { state.loading = false }

        let end = Date()
        let minutes = state.rangeMinutes
        let start = end.addingTimeInterval(TimeInterval(-minutes * 60))
        let step = chartStep(rangeMinutes: minutes)

        let queries = buildQueries()

        // Empty query strings are a signal to skip — Prometheus rejects them
        // with HTTP 400. Don't fire a request just to throw.
        @Sendable func run(_ q: String) async throws -> [PromSeries] {
            guard !q.isEmpty else { return [] }
            return try await prom.queryRange(q, start: start, end: end, step: step)
        }

        do {
            async let cpu  = run(queries.cpu)
            async let mem  = run(queries.mem)
            async let rx   = run(queries.rx)
            async let tx   = run(queries.tx)
            async let disk = run(queries.disk)

            let cpuS  = try await cpu
            let memS  = try await mem
            let rxS   = try await rx
            let txS   = try await tx
            let diskS = try await disk

            state.cpuSeries       = flatten(cpuS, groupBy: queries.groupBy)
            state.memorySeries    = flatten(memS, groupBy: queries.groupBy)
            state.networkRxSeries = flatten(rxS, groupBy: nil)
            state.networkTxSeries = flatten(txS, groupBy: nil)
            state.diskSeries      = flatten(diskS, groupBy: nil)
            state.error = nil
            state.lastFetched = Date()
        } catch {
            state.error = "\(error)"
        }
    }

    /// Pick a sensible step so the chart has ~60 points across the window.
    private func chartStep(rangeMinutes: Int) -> TimeInterval {
        let secs = max(15, (rangeMinutes * 60) / 60)
        return TimeInterval(secs)
    }

    private func flatten(_ series: [PromSeries], groupBy: String?) -> [MetricSeries] {
        series.map { s in
            let label: String
            if let key = groupBy, let v = s.labels[key], !v.isEmpty {
                label = v
            } else {
                label = "value"
            }
            let pts = s.points
                .filter { !$0.value.isNaN && !$0.value.isInfinite }
                .map { MetricPointFlat(timestamp: $0.timestamp, value: $0.value) }
            return MetricSeries(label: label, points: pts)
        }
    }

    // MARK: - PromQL per mode

    private struct Queries {
        let cpu: String
        let mem: String
        let rx: String
        let tx: String
        let disk: String
        let groupBy: String?
    }

    private func buildQueries() -> Queries {
        switch mode {
        case .pod:
            return podQueries()
        case .node:
            return nodeQueries()
        case .workload:
            return Queries(cpu: "", mem: "", rx: "", tx: "", disk: "", groupBy: nil)
        }
    }

    private func podQueries() -> Queries {
        let pod = tab.name
        let ns = tab.namespace ?? ""
        let f = #"pod="\#(pod)", namespace="\#(ns)""#
        return Queries(
            cpu:  "sum(rate(container_cpu_usage_seconds_total{\(f), container!=\"\", container!=\"POD\"}[2m])) by (container)",
            mem:  "sum(container_memory_working_set_bytes{\(f), container!=\"\", container!=\"POD\"}) by (container)",
            rx:   "sum(rate(container_network_receive_bytes_total{\(f)}[2m]))",
            tx:   "sum(rate(container_network_transmit_bytes_total{\(f)}[2m]))",
            disk: "",  // not meaningful per-pod by default
            groupBy: "container")
    }

    private func nodeQueries() -> Queries {
        let node = tab.name
        // node-exporter is usually labelled with kubernetes_node by Lens's
        // Prometheus. We also fall back to `instance` matching on the node's
        // internal IP via a regex — for now we go with kubernetes_node only.
        let f = #"kubernetes_node="\#(node)""#
        return Queries(
            cpu:  "100 * (1 - avg(rate(node_cpu_seconds_total{\(f), mode=\"idle\"}[2m])))",
            mem:  "node_memory_MemTotal_bytes{\(f)} - node_memory_MemAvailable_bytes{\(f)}",
            rx:   "sum(rate(node_network_receive_bytes_total{\(f), device!~\"lo|veth.*|docker.*|cni.*|flannel.*|cilium.*\"}[2m]))",
            tx:   "",
            disk: "node_filesystem_size_bytes{\(f), mountpoint=\"/\"} - node_filesystem_avail_bytes{\(f), mountpoint=\"/\"}",
            groupBy: nil)
    }
}

// MARK: - Chart card

private struct MetricChartCard: View {
    let title: String
    let series: [MetricSeries]
    let unit: String
    let yFormat: (Double) -> String
    let tint: Color

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(title)
                    .font(.callout.weight(.medium))
                Spacer()
                if let last = latest {
                    Text(yFormat(last))
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
            }

            if series.isEmpty || series.allSatisfy({ $0.points.isEmpty }) {
                emptyState
            } else {
                chart
            }

            // Legend for multi-series charts.
            if series.count > 1 {
                FlowLayout(spacing: 8) {
                    ForEach(series) { s in
                        HStack(spacing: 4) {
                            Circle().fill(tint).frame(width: 7, height: 7)
                            Text(s.label).font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                }
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 8)
                .fill(Color(NSColor.controlBackgroundColor)))
        .overlay(
            RoundedRectangle(cornerRadius: 8)
                .strokeBorder(Color.secondary.opacity(0.15)))
    }

    private var latest: Double? {
        let all = series.flatMap(\.points)
        return all.max(by: { $0.timestamp < $1.timestamp })?.value
    }

    @ViewBuilder private var chart: some View {
        // Build a flat list for Charts.
        let flat: [(MetricSeries.ID, String, MetricPointFlat)] = series.flatMap { s in
            s.points.map { (s.id, s.label, $0) }
        }
        Chart {
            ForEach(Array(flat.enumerated()), id: \.offset) { _, row in
                LineMark(
                    x: .value("t", row.2.timestamp),
                    y: .value(unit, row.2.value)
                )
                .foregroundStyle(by: .value("series", row.1))
                .interpolationMethod(.monotone)
            }
        }
        .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
        .chartYAxis {
            AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) { value in
                AxisGridLine()
                AxisValueLabel {
                    if let d = value.as(Double.self) {
                        Text(yFormat(d)).font(.caption2)
                    }
                }
            }
        }
        .chartLegend(.hidden)  // we render our own compact legend above
        .frame(height: 180)
    }

    @ViewBuilder private var emptyState: some View {
        VStack(spacing: 4) {
            Image(systemName: "chart.line.uptrend.xyaxis")
                .font(.title3).foregroundStyle(.tertiary)
            Text("No samples in range").font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, minHeight: 160)
        .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
    }
}

// MARK: - Tiny FlowLayout for the legend chips

private struct FlowLayout: Layout {
    var spacing: CGFloat = 4

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let maxWidth = proposal.width ?? .infinity
        var width: CGFloat = 0
        var height: CGFloat = 0
        var rowWidth: CGFloat = 0
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if rowWidth + size.width > maxWidth {
                width = max(width, rowWidth)
                height += rowHeight + spacing
                rowWidth = 0; rowHeight = 0
            }
            rowWidth += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
        width = max(width, rowWidth)
        height += rowHeight
        return CGSize(width: width, height: height)
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        var x = bounds.minX
        var y = bounds.minY
        var rowHeight: CGFloat = 0
        for view in subviews {
            let size = view.sizeThatFits(.unspecified)
            if x + size.width > bounds.maxX {
                x = bounds.minX
                y += rowHeight + spacing
                rowHeight = 0
            }
            view.place(at: CGPoint(x: x, y: y), proposal: .unspecified)
            x += size.width + spacing
            rowHeight = max(rowHeight, size.height)
        }
    }
}
