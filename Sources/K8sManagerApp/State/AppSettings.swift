import Foundation
import Observation

/// App-wide preferences. Persisted to UserDefaults; @Observable so views and
/// the polling loops both react when the user changes a slider.
@MainActor
@Observable
final class AppSettings {
    static let shared = AppSettings()

    /// How often metrics-server is polled for live CPU / memory numbers.
    var metricsRefreshSeconds: Int = 10 {
        didSet { saveInt("metricsRefreshSeconds", metricsRefreshSeconds) }
    }

    /// How often Prometheus charts refresh on the cluster overview and the
    /// per-resource Metrics tab.
    var prometheusRefreshSeconds: Int = 30 {
        didSet { saveInt("prometheusRefreshSeconds", prometheusRefreshSeconds) }
    }

    /// Default window (in minutes) for the per-resource metrics charts.
    var defaultRangeMinutes: Int = 30 {
        didSet { saveInt("defaultRangeMinutes", defaultRangeMinutes) }
    }

    private init() {
        let d = UserDefaults.standard
        self.metricsRefreshSeconds   = readInt(d, "metricsRefreshSeconds",   default: 10)
        self.prometheusRefreshSeconds = readInt(d, "prometheusRefreshSeconds", default: 30)
        self.defaultRangeMinutes     = readInt(d, "defaultRangeMinutes",     default: 30)
    }

    // MARK: - Persistence helpers

    private func saveInt(_ key: String, _ value: Int) {
        UserDefaults.standard.set(value, forKey: key)
    }
}

private func readInt(_ d: UserDefaults, _ key: String, default fallback: Int) -> Int {
    guard d.object(forKey: key) != nil else { return fallback }
    let v = d.integer(forKey: key)
    return v == 0 ? fallback : v
}
