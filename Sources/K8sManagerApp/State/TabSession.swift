import Foundation
import Observation
import KubeClient

/// Which sub-view of a tab is currently showing.
enum TabView: String, Codable, CaseIterable, Hashable {
    case yaml, describe, data, logs, exec, metrics

    var label: String {
        switch self {
        case .yaml: return "YAML"
        case .describe: return "Describe"
        case .data: return "Data"
        case .logs: return "Logs"
        case .exec: return "Exec"
        case .metrics: return "Metrics"
        }
    }

    var icon: String {
        switch self {
        case .yaml: return "doc.text"
        case .describe: return "list.bullet.rectangle"
        case .data: return "key.horizontal"
        case .logs: return "text.alignleft"
        case .exec: return "terminal"
        case .metrics: return "chart.line.uptrend.xyaxis"
        }
    }
}

/// One open piece of work. Survives sidebar navigation, namespace changes,
/// and resource-type switches. Owns long-lived per-view state (websocket,
/// log task, YAML drafts) so view rebuilds don't kill it.
@MainActor
@Observable
final class TabSession: Identifiable {
    let id = UUID()

    /// Weak link back to the store, used to resolve `liveObject`.
    weak var store: ClusterStore?

    // Identity of the underlying object — never changes after init.
    let resource: APIResource
    let namespace: String?
    let name: String
    let kind: String

    /// Which sub-view is showing.
    var view: TabView

    /// Preview tabs are replaceable: opening another preview kicks this one
    /// out. Promoted to pinned on double-click or ⌘+click.
    var isPreview: Bool

    /// Per-view state objects. Lazily populated so an unopened terminal tab
    /// doesn't allocate a TerminalBridge until needed.
    let yamlState = YAMLTabState()
    let dataState = DataTabState()
    let logsState = LogsTabState()
    let execState = ExecTabState()
    let metricsState = MetricsTabState()

    /// Set to true the first time the watch reports our object DELETED — the
    /// tab strip can show a warning glyph.
    var underlyingDeleted = false

    init(
        store: ClusterStore,
        resource: APIResource,
        namespace: String?,
        name: String,
        kind: String,
        view: TabView,
        isPreview: Bool
    ) {
        self.store = store
        self.resource = resource
        self.namespace = namespace
        self.name = name
        self.kind = kind
        self.view = view
        self.isPreview = isPreview
    }

    /// Resolve the most recent server-side version of this object via the
    /// store's watched collections.
    var liveObject: KubernetesObject? {
        guard let store else { return nil }
        let key = gvrKey(resource)
        return store.objects[key]?.first(where: {
            $0.namespace == namespace && $0.name == name
        })
    }

    /// Short, human-friendly title used on the tab chip.
    var title: String {
        if let ns = namespace, !ns.isEmpty {
            return "\(name)"
        }
        return name
    }

    /// Tooltip — full context.
    var subtitle: String {
        let nsLabel = namespace ?? "cluster"
        return "\(kind) · \(nsLabel) · \(view.label)"
    }

    /// Cancel anything long-running attached to this tab.
    func teardown() async {
        logsState.task?.cancel()
        logsState.task = nil
        execState.pumpTask?.cancel()
        execState.pumpTask = nil
        if let session = execState.session {
            await session.close()
        }
        execState.session = nil
    }
}

// MARK: - Per-view state

@MainActor
@Observable
final class YAMLTabState {
    var isEditing: Bool = false
    var draft: String = ""
    var applying: Bool = false
    var error: String?
    var lastObjectID: String = ""

    /// Holder for the persistent NSTextView used by CodeEditorView. Created
    /// once per tab, kept across SwiftUI rebuilds, so tab switches don't
    /// re-tokenize and re-render the whole YAML.
    @ObservationIgnored
    let editorHolder = EditorHolder()
}

@MainActor
@Observable
final class DataTabState {
    var entries: [DataEntry] = []
    var snapshot: [DataEntry] = []
    var revealAll: Bool = false
    var applying: Bool = false
    var error: String?
    var notice: String?
    var lastObjectID: String = ""
}

@MainActor
@Observable
final class LogsTabState {
    var containers: [String] = []
    var selectedContainer: String?
    var follow: Bool = true
    var tailLines: Int = 1000
    var loading: Bool = false
    var error: String?
    var task: Task<Void, Never>?

    /// Persistent NSScrollView+NSTextView for the log buffer. Append-only.
    /// Owns scroll-position tracking and the "stay at bottom" autoscroll flag.
    @ObservationIgnored
    let holder = LogsHolder()
}

/// Per-tab state for the Metrics view. Keeps the most recent PromQL series
/// in memory so flipping back to the tab is instant — the refresh loop only
/// runs while the tab is visible.
@MainActor
@Observable
final class MetricsTabState {
    /// Selected window, in minutes. Initialised from AppSettings.defaultRangeMinutes.
    var rangeMinutes: Int = 30
    /// Last fetched series, keyed by chart panel.
    var cpuSeries: [MetricSeries] = []
    var memorySeries: [MetricSeries] = []
    var networkRxSeries: [MetricSeries] = []
    var networkTxSeries: [MetricSeries] = []
    var diskSeries: [MetricSeries] = []
    var loading: Bool = false
    var error: String?
    var lastFetched: Date?
}

/// Flat point-with-series-label representation that's easy to feed to
/// SwiftUI Charts.
struct MetricSeries: Identifiable, Hashable {
    let id = UUID()
    let label: String
    let points: [MetricPointFlat]
}

struct MetricPointFlat: Identifiable, Hashable {
    let id = UUID()
    let timestamp: Date
    let value: Double
}

@MainActor
@Observable
final class ExecTabState {
    var containers: [String] = []
    var selectedContainer: String?
    var shell: String = "sh"
    var session: ExecSession?
    var connecting: Bool = false
    var error: String?
    var pumpTask: Task<Void, Never>?

    /// Persistent terminal NSView. Created on first render, retained here
    /// across SwiftUI view rebuilds — so switching tabs doesn't reset the
    /// scrollback, cursor, or in-flight ANSI state. Bytes from the pump task
    /// land on this instance even while the tab is off-screen; SwiftTerm's
    /// model updates regardless of whether the view is mounted in a window.
    @ObservationIgnored
    var terminal: AnyObject?

    func feed(_ data: Data) {
        guard let t = terminal else { return }
        (t as! SwiftTermTerminalProxy).feed(data: data)
    }
    func feed(_ text: String) {
        guard let t = terminal else { return }
        (t as! SwiftTermTerminalProxy).feed(text: text)
    }
}

/// Tiny protocol so TabSession (in this module, which can't import SwiftTerm
/// without a cycle in test builds) can talk to the terminal without naming
/// the concrete type. The conformance lives next to TerminalRepresentable.
@MainActor
protocol SwiftTermTerminalProxy: AnyObject {
    func feed(data: Data)
    func feed(text: String)
}
