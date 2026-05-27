import SwiftUI
import Charts

/// A point in a time-series sparkline.
struct MetricPoint: Identifiable, Hashable {
    let id = UUID()
    let date: Date
    let value: Double
}

/// Sparkline-style line chart for a single time series. Used in the cluster
/// overview and per-pod/node detail panes.
struct Sparkline: View {
    let title: String
    let unit: String
    let points: [MetricPoint]
    let color: Color
    /// Optional explicit y-axis upper bound. nil = auto.
    var yMax: Double? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.caption.weight(.medium)).foregroundStyle(.secondary)
                Spacer()
                if let last = points.last {
                    Text("\(formatted(last.value)) \(unit)")
                        .font(.caption.monospaced())
                }
            }
            if points.isEmpty {
                Text("No data")
                    .font(.caption2)
                    .foregroundStyle(.tertiary)
                    .frame(maxWidth: .infinity, minHeight: 60, alignment: .center)
                    .background(Color.secondary.opacity(0.05), in: RoundedRectangle(cornerRadius: 4))
            } else {
                Chart(points) { p in
                    LineMark(x: .value("t", p.date), y: .value("v", p.value))
                        .foregroundStyle(color)
                        .interpolationMethod(.monotone)
                    AreaMark(x: .value("t", p.date), y: .value("v", p.value))
                        .foregroundStyle(color.opacity(0.18))
                        .interpolationMethod(.monotone)
                }
                .chartYScale(domain: yDomain)
                .chartXAxis { AxisMarks(values: .automatic(desiredCount: 4)) }
                .chartYAxis { AxisMarks(position: .leading, values: .automatic(desiredCount: 3)) }
                .frame(height: 80)
            }
        }
    }

    private var yDomain: ClosedRange<Double> {
        let maxV = yMax ?? (points.map(\.value).max() ?? 1)
        return 0 ... max(0.001, maxV * 1.1)
    }

    private func formatted(_ v: Double) -> String {
        if abs(v) >= 1_000_000 { return String(format: "%.2fM", v / 1_000_000) }
        if abs(v) >= 1_000 { return String(format: "%.1fk", v / 1_000) }
        if abs(v) < 1 && v > 0 { return String(format: "%.3f", v) }
        return String(format: "%.1f", v)
    }
}

/// Horizontal usage bar — used in compact rows like the per-node section.
struct UsageBar: View {
    let used: Double
    let total: Double
    let tint: Color

    var body: some View {
        let pct = total > 0 ? min(used / total, 1.5) : 0
        GeometryReader { geo in
            ZStack(alignment: .leading) {
                RoundedRectangle(cornerRadius: 3)
                    .fill(Color.secondary.opacity(0.18))
                RoundedRectangle(cornerRadius: 3)
                    .fill(barColor(pct))
                    .frame(width: geo.size.width * min(pct, 1))
            }
        }
        .frame(height: 8)
    }

    private func barColor(_ pct: Double) -> Color {
        if pct >= 0.9 { return .red }
        if pct >= 0.75 { return .orange }
        return tint
    }
}

// MARK: - Number formatting helpers

enum Fmt {
    /// CPU cores (e.g. 1.43) → "1.43" or "143m" if < 1.
    static func cores(_ cores: Double) -> String {
        if cores >= 1 { return String(format: "%.2f", cores) }
        return String(format: "%dm", Int(cores * 1000))
    }

    static func bytes(_ b: Int64) -> String {
        let units = ["B", "Ki", "Mi", "Gi", "Ti", "Pi"]
        var v = Double(b)
        var idx = 0
        while v >= 1024 && idx < units.count - 1 { v /= 1024; idx += 1 }
        if idx == 0 { return "\(b) B" }
        return String(format: "%.1f %@", v, units[idx])
    }

    static func percent(_ ratio: Double) -> String {
        String(format: "%.0f%%", ratio * 100)
    }
}
