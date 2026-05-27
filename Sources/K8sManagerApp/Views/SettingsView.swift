import SwiftUI

/// Preferences sheet. Surfaces the polling intervals so users can crank them
/// down for faster feedback or up to ease load on small clusters / Prometheus.
struct SettingsView: View {
    @Environment(AppSettings.self) private var settings
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        @Bindable var settings = settings

        VStack(alignment: .leading, spacing: 0) {
            HStack {
                Text("Preferences").font(.headline)
                Spacer()
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark.circle.fill")
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
            }
            .padding(.bottom, 12)

            Form {
                Section("Refresh intervals") {
                    intervalRow(
                        title: "metrics-server",
                        subtitle: "Live CPU and memory in lists and the cluster overview.",
                        value: $settings.metricsRefreshSeconds,
                        range: 2...60,
                        unit: "s")

                    intervalRow(
                        title: "Prometheus",
                        subtitle: "Historical charts. Each tab fetches on this cadence while open.",
                        value: $settings.prometheusRefreshSeconds,
                        range: 10...300,
                        unit: "s")
                }

                Section("Default time range") {
                    intervalRow(
                        title: "Metrics tab window",
                        subtitle: "How far back the per-pod / per-node Metrics tab loads on first open.",
                        value: $settings.defaultRangeMinutes,
                        range: 5...720,
                        unit: "min")
                }

                Section {
                    Text("Settings persist per user via UserDefaults. They take effect on the next refresh tick.")
                        .font(.caption).foregroundStyle(.secondary)
                }
            }
            .formStyle(.grouped)
        }
        .padding(16)
        .frame(width: 460)
    }

    @ViewBuilder
    private func intervalRow(title: String, subtitle: String,
                             value: Binding<Int>, range: ClosedRange<Int>,
                             unit: String) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                VStack(alignment: .leading) {
                    Text(title).font(.callout.weight(.medium))
                    Text(subtitle).font(.caption).foregroundStyle(.secondary)
                }
                Spacer()
                Text("\(value.wrappedValue) \(unit)")
                    .font(.callout.monospacedDigit())
                    .frame(width: 60, alignment: .trailing)
                Stepper("", value: value, in: range)
                    .labelsHidden()
                    .frame(width: 16)
            }
            Slider(value: Binding(
                get: { Double(value.wrappedValue) },
                set: { value.wrappedValue = Int($0) }
            ), in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
        }
    }
}
