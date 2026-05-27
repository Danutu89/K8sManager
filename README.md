# K8sManager

A native macOS Kubernetes manager. SwiftUI on top, NIO + NIOSSL underneath.
No Electron, no JS runtime, no Helm chart that installs an extension that
installs another extension. Just a small Swift binary that talks straight
to your apiserver.

Built because Lens idles at 500 MB–1 GB and feels heavy. This one launches
in <1 s, idles around ~120 MB with a few tabs open, and has the keyboard
shortcuts you'd expect.

## Status

**Personal tool, alpha quality.** Works against my k3s cluster and probably
yours. Read-only paths are well-trodden; mutations have only been exercised
on real workloads I'm comfortable destroying. If you point it at a
production cluster, watch the action confirmations.

## What it does

### Browse
- **Three-pane layout** — resource sidebar → object list → detail tabs.
- **Every resource the cluster serves**, including CRDs. Built-ins +
  `apiextensions.k8s.io/v1/customresourcedefinitions` discovered up front
  and listed by API group.
- **Live updates everywhere** via the watch API
  (`?watch=true&allowWatchBookmarks=true`), auto-reconnecting with
  `resourceVersion` resume and 410-Gone recovery.
- **Multi-namespace filter** as chips with a search-able popover —
  useful when you have 50 namespaces.
- **Pinned + Recent** sections in the sidebar, persisted per-cluster.
- **Command palette (⌘K)** — fuzzy match across contexts, namespaces,
  resource types, pinned/recent items, and live objects in the cluster.

### Tabs
- **Real tab strip** in the detail pane. Single-click previews, double-click
  pins, ⌘-click opens in the background, right-click → "Open in New Window"
  pops a tab out to a standalone macOS window (drag to your second monitor).
- **State survives switching** — terminal scrollback, log buffers, YAML
  drafts, edit state all live on the tab, not on the view tree. Switching
  tabs is instant.
- **Per-cluster tabs** — switching context restores the previous cluster's
  tabs untouched.

### Edit
- **YAML editor** — NSTextView-backed, live syntax highlighting, ⌘F find,
  undo/redo, horizontal scroll for long lines. Apply with ⌘S.
- **Direct JSONValue → YAML emitter** with kubectl-style key ordering
  (`apiVersion, kind, metadata, spec, status, …`) and proper block scalars
  (`|`) for multi-line ConfigMap values. No NSNumber-bridging fragility.
- **Secret / ConfigMap data editor** — per-key cards with base64
  auto-decode, reveal toggles (global + per-row), inline edit, add/delete,
  copy. Apply round-trips through `PUT`, preserving everything you didn't
  touch.

### Run / debug
- **Pod logs** — snapshot first (`tailLines=1000`, follow=false) so first
  paint is instant, then `follow=true&sinceTime=<last>` so the stream
  resumes without duplicates. Native `NSTextView` so ⌘F works and 100k-line
  buffers don't lag. Auto-scroll only when you're already at the bottom.
  "Load older" doubles the snapshot size up to 50 000 lines.
- **Pod exec** — full WebSocket exec session via the standard
  `v4.channel.k8s.io` subprotocol, channel-multiplexed
  stdin/stdout/stderr/resize. Embedded
  [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm) terminal
  preserves scrollback across tab switches; bytes arriving while the tab is
  off-screen still land in the buffer.

### Mutate
Each resource gets per-kind action buttons in a header bar:

- **Pod** — Restart (delete + let controller respawn), Evict (PDB-aware),
  copy `kubectl port-forward` / `exec` / `logs` commands.
- **Deployment** — Scale (stepper sheet via `/scale` subresource), Restart
  (annotation stamp), Pause/Resume rollout, Rollback (lists revisions from
  owned ReplicaSets, lets you pick).
- **StatefulSet / ReplicaSet / DaemonSet** — Scale, Restart where applicable.
- **Node** — Cordon/Uncordon, Drain (cordon → evict non-DS / non-mirror
  pods one by one with live progress).
- **CronJob** — Trigger now (creates a Job from `spec.jobTemplate`),
  Suspend/Resume.
- **Service / Ingress** — Open URL, copy ClusterIP, copy port-forward.

All actions go through the same watch path — the `MODIFIED` event flows
back through the store and your tabs reflect the change without a refresh.

### Cluster overview
- **Summary cards** — Nodes, CPU, Memory, Pods with usage bars.
- **Per-node panel** — status dot, control-plane / cordoned chips,
  kubelet version, CPU + Memory bars.
- **Sparklines** for last 30 minutes if Prometheus is reachable.

### Metrics
- **Live CPU + Memory columns** on Pod and Node lists, refreshed from
  `metrics.k8s.io/v1beta1` every 10 seconds (configurable).
- **Per-pod Metrics tab** with historical CPU per container, Memory per
  container, Network RX, Network TX. Time range selector 15m → 12h.
- **Per-node Metrics tab** with CPU %, Memory, Disk usage (rootfs),
  Network RX.
- **Prometheus auto-discovery** — tries common installs in this order:
  - `lens-metrics/prometheus`
  - `monitoring/prometheus-k8s` (kube-prometheus-stack)
  - `monitoring/prometheus-server`
  - `monitoring/prometheus`
  - `prometheus/prometheus-server`
  - `observability/prometheus`
- **Talks to Prometheus through the apiserver service proxy**, so it
  reuses your existing mTLS — no extra port-forward, no extra auth.
- **Read-only** — only `GET /query` and `GET /query_range`. No writes,
  no `/admin/*`.

### Preferences (⌘,)
Refresh intervals are not hardcoded. Three sliders:
- metrics-server refresh (2 – 60 s, default 10)
- Prometheus refresh (10 – 300 s, default 30)
- Metrics tab window (5 – 720 min, default 30)

Persisted via `UserDefaults`, picked up on the next poll tick.

## Why it doesn't lag

The pieces that would normally cost the most are AppKit views owned by
state objects, not the SwiftUI view tree. When you switch tabs:

- The persistent `SwiftTerm.TerminalView` is re-parented (not recreated) into
  a fresh outer host view. Scrollback, cursor, ANSI state survive.
- The persistent `NSTextView` behind the YAML editor is re-parented the
  same way — no re-tokenisation of a 2000-line document on every tab
  switch.
- The log viewer's `NSScrollView` lives on the tab state, so its append-only
  buffer doesn't get rebuilt either.

Watches are one HTTP request per resource type, multiplexed across tabs.
Auto-reconnect on stream end uses last-seen `resourceVersion`; on `410 Gone`
we drop the version and re-list.

## Requirements

- **macOS 14** or newer (uses Swift's `@Observable` macro and
  `NavigationSplitView`).
- **Xcode 15+** or Swift 5.9 toolchain on the command line.
- A kubeconfig at `~/.kube/config` (or `$KUBECONFIG`). k3s, minikube,
  Docker Desktop, and any cluster using static client cert + custom CA
  work out of the box.

## Auth — what works

- **mTLS via inline-base64 PEM** in kubeconfig — `certificate-authority-data`,
  `client-certificate-data`, `client-key-data`. This is k3s, minikube,
  Docker Desktop, kind.
- **mTLS via file paths** — `certificate-authority`, `client-certificate`,
  `client-key`.
- **Bearer tokens** — works for managed clusters *if* you've already
  baked the token into your kubeconfig (e.g. via a long-lived
  ServiceAccount). Exec auth plugins
  (`aws-iam-authenticator`, `gke-gcloud-auth-plugin`, `azure`) **are not
  handled yet** — adding them is shelling out to the named binary and
  parsing its `ExecCredential` JSON, ~80 lines, hasn't bubbled to the top
  of the list.
- **Basic auth** username/password.

If your kubeconfig requires an exec plugin and you want to use this
anyway, the lazy workaround is to run `kubectl proxy &` and point
something else at `http://127.0.0.1:8001`. There's no UI for that yet.

## Build

```bash
git clone git@github.com:danutu89/K8sManager.git
cd K8sManager
swift build              # debug
swift run K8sManagerApp  # opens a window, auto-connects to current-context
```

A real `.app` bundle:

```bash
swift build -c release
mkdir -p K8sManager.app/Contents/MacOS
cp .build/release/K8sManagerApp K8sManager.app/Contents/MacOS/K8sManager
cat > K8sManager.app/Contents/Info.plist <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>CFBundleExecutable</key><string>K8sManager</string>
  <key>CFBundleIdentifier</key><string>systems.navitech.K8sManager</string>
  <key>CFBundleName</key><string>K8sManager</string>
  <key>CFBundleShortVersionString</key><string>0.1</string>
  <key>CFBundleVersion</key><string>1</string>
  <key>LSMinimumSystemVersion</key><string>14.0</string>
  <key>NSHighResolutionCapable</key><true/>
</dict>
</plist>
PLIST
open K8sManager.app
```

Stripped release binary is ~6–8 MB.

## CLI

A small `k8sm` subcommand also ships from the same package — handy for
quick sanity checks:

```bash
swift run k8sm info                   # /version + current context
swift run k8sm contexts               # list kubeconfig contexts
swift run k8sm crds --verbose         # every CRD with group/version/scope
swift run k8sm resources              # every resource (built-ins + CRDs)
swift run k8sm watch pods             # live watch
swift run k8sm watch traefik.io/v1alpha1/ingressroutes
```

## Layout

```
Sources/
├── KubeClient/                Reusable Swift library
│   ├── Kubeconfig.swift         YAML loading + context resolution
│   ├── KubeClient.swift         HTTP client, mTLS, auth header plumbing
│   ├── Models.swift             KubernetesObject, WatchEvent, APIResource
│   ├── JSONValue.swift          Dynamic JSON for CRDs
│   ├── YAMLEmitter.swift        Direct JSONValue → YAML
│   ├── Discovery.swift          listCRDs, discoverAllResources
│   ├── Watch.swift              watch + watchWithReconnect
│   ├── Logs.swift               streamPodLogs (snapshot + follow)
│   ├── Exec.swift               WebSocket exec, v4.channel.k8s.io
│   ├── Mutations.swift          delete, update, applyYAML, getObject
│   ├── Actions.swift            scale, restart, pause, rollback, drain,
│   │                            cordon, evict, suspend/trigger CronJob
│   ├── Metrics.swift            metrics.k8s.io (NodeMetric, PodMetric,
│   │                            quantity parsers)
│   └── Prometheus.swift         PromQL via apiserver service proxy
├── k8sm/                       CLI demo
└── K8sManagerApp/             SwiftUI app
    ├── App.swift                @main, AppDelegate, scenes
    ├── State/
    │   ├── AppSession.swift     per-cluster store cache, palette/settings flags
    │   ├── ClusterStore.swift   resources, watches, tabs, pinned/recent, metrics
    │   ├── TabSession.swift     per-tab state (yaml/data/logs/exec/metrics)
    │   ├── Workspace.swift      Codable refs + UserDefaults persistence
    │   └── AppSettings.swift    refresh interval prefs
    └── Views/
        ├── ContentView.swift          NavigationSplitView root + palette overlay
        ├── SidebarView.swift          Cluster overview entry, Pinned, Recent, resources
        ├── ObjectListView.swift       Live table with CPU/Mem columns
        ├── DetailHostView.swift       Hosts the tab strip + active tab
        ├── TabStripView.swift         Xcode-style tab bar
        ├── TabContentView.swift       Dispatch by tab kind + view
        ├── ClusterOverviewView.swift  Summary cards + sparklines + node panel
        ├── ResourceActionsView.swift  Per-kind action buttons + sheets
        ├── YAMLView.swift             View / edit / apply
        ├── DataEditorView.swift       Secrets + ConfigMaps
        ├── PodLogsView.swift          Snapshot + follow
        ├── LogsScrollView.swift       NSScrollView holder (KubeClient-free,
        │                              works around a compiler quirk)
        ├── PodExecView.swift          WebSocket exec wired to terminal
        ├── TerminalView.swift         SwiftTerm bridge + host
        ├── CodeEditorView.swift       NSTextView holder + YAML highlighter
        ├── YAMLHighlighter.swift      Per-line tokenizer
        ├── MetricsCharts.swift        Sparkline, UsageBar, Fmt helpers
        ├── MetricsTabView.swift       Per-pod / per-node historical charts
        ├── PoppedTabView.swift        Standalone window for a popped tab
        ├── CommandPaletteView.swift   ⌘K fuzzy palette
        └── SettingsView.swift         ⌘, preferences sheet
```

## Architecture notes

- **HTTP**: [async-http-client](https://github.com/swift-server/async-http-client)
  rather than URLSession. URLSession can't accept raw PEM client cert +
  key without round-tripping through PKCS#12 and a `SecIdentity`.
  AsyncHTTPClient takes them directly via NIOSSL. One forced choice
  along the way: it has to use `MultiThreadedEventLoopGroup` (BSD sockets
  + NIOSSL), not the platform-default `.singleton` provider — the latter
  picks Network.framework which doesn't support TLS client cert chains.
- **WebSockets**: [websocket-kit](https://github.com/vapor/websocket-kit)
  shares the same `TLSConfiguration` as the HTTP client, so exec inherits
  the same mTLS posture.
- **YAML**: [Yams](https://github.com/jpsim/Yams) for parsing the
  kubeconfig and user-edited YAML on apply. *Not* for emitting — that path
  loses bool/int distinction via NSNumber bridging on K8s objects. So
  there's a hand-rolled emitter (`YAMLEmitter.swift`) that walks our
  `JSONValue` tree directly.
- **Terminal**: [SwiftTerm](https://github.com/migueldeicaza/SwiftTerm).
- **State**: Swift's `@Observable` macro throughout, `@MainActor` on the
  big stores. Watches are owned by `Task`s in the store so they cancel
  cleanly on context switch.

## Caveats

- Exec auth plugins (AWS / GKE / Azure) not handled — see "Auth" above.
- **Port-forward** is the SPDY-stream-multiplexing protocol, separate from
  the WebSocket exec one. For now: per-resource buttons copy a
  `kubectl port-forward` command to your clipboard.
- **Server-side apply** isn't wired — Apply uses PUT (replace) like
  `kubectl replace`. Switching to `PATCH application/apply-patch+yaml` is a
  small change in [Mutations.swift](Sources/KubeClient/Mutations.swift).
- **Cluster overview history** only renders when Prometheus is reachable
  through the apiserver service proxy — usually fine for in-cluster
  installs, won't work for Prometheus that's only exposed via an ingress.
- **Tests** assume a full Xcode toolchain. The CommandLineTools-only
  setup builds fine but `swift test` won't find `XCTest`.

## Contributing

Pull requests welcome. This is a personal tool that grew big enough to
share, not a finished product. Pick a "caveat" from above and have at it.

## License

MIT — see [LICENSE](LICENSE).

---

Built with [Claude Code](https://claude.com/claude-code).
