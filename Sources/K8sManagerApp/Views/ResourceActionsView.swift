import SwiftUI
import AppKit
import KubeClient

/// Per-kind action toolbar shown above each tab's view picker. Adapts to
/// what the resource supports. Calls flow through ``ClusterStore`` so the
/// watch picks up the resulting MODIFIED event automatically.
struct ResourceActionsView: View {
    let tab: TabSession
    let object: KubernetesObject

    @Environment(ClusterStore.self) private var store

    @State private var showScale = false
    @State private var showRollback = false
    @State private var showCronTrigger = false
    @State private var showDrainProgress = false
    @State private var processing = false
    @State private var message: String?
    @State private var isError = false

    var body: some View {
        HStack(spacing: 4) {
            actionsForKind
            Spacer(minLength: 8)
            if processing {
                ProgressView().controlSize(.small)
            }
            if let m = message {
                Text(m)
                    .font(.caption)
                    .foregroundStyle(isError ? .red : .green)
                    .lineLimit(1)
                    .help(m)
                    .transition(.opacity)
            }
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .sheet(isPresented: $showScale) {
            ScaleSheet(tab: tab, currentReplicas: currentReplicas) { result in
                await complete(result, success: "Scaled")
            }
        }
        .sheet(isPresented: $showRollback) {
            RollbackSheet(tab: tab) { result in
                await complete(result, success: "Rolled back")
            }
        }
        .sheet(isPresented: $showDrainProgress) {
            DrainProgressSheet(nodeName: tab.name)
        }
    }

    private var currentReplicas: Int {
        object.raw["spec"]?["replicas"]?.intValue.map(Int.init) ?? 1
    }

    // MARK: - Per-kind action sets

    @ViewBuilder
    private var actionsForKind: some View {
        switch tab.kind {
        case "Pod":            podActions
        case "Deployment":     deploymentActions
        case "StatefulSet":    statefulSetActions
        case "DaemonSet":      daemonSetActions
        case "ReplicaSet":     replicaSetActions
        case "Node":           nodeActions
        case "CronJob":        cronJobActions
        case "Job":            jobActions
        case "Service":        serviceActions
        case "Ingress":        ingressActions
        case "Secret", "ConfigMap": configActions
        default:               genericActions
        }
    }

    // MARK: Pod

    @ViewBuilder private var podActions: some View {
        ActionButton("Restart", icon: "arrow.clockwise") {
            confirmingDestructive("Delete pod \(tab.name)? Its controller will recreate it.") {
                try await deletePod()
            }
        }
        ActionButton("Evict", icon: "arrow.up.bin", role: .destructive) {
            confirmingDestructive("Evict pod \(tab.name)? PDBs will be respected.") {
                guard let ns = tab.namespace else { return }
                try await store.client.evictPod(namespace: ns, name: tab.name)
            }
        }
        ActionDivider()
        copyPortForwardButton
        copyShellCommandButton
        copyLogsCommandButton
    }

    // MARK: Deployment

    @ViewBuilder private var deploymentActions: some View {
        ActionButton("Scale…", icon: "arrow.up.and.down") { showScale = true }
        ActionButton("Restart", icon: "arrow.clockwise") {
            try await store.client.rolloutRestart(
                group: tab.resource.group, version: tab.resource.version,
                plural: tab.resource.name, namespace: tab.namespace, name: tab.name)
        }
        let isPaused = object.raw["spec"]?["paused"]?.boolValue ?? false
        ActionButton(isPaused ? "Resume" : "Pause", icon: isPaused ? "play.fill" : "pause.fill") {
            guard let ns = tab.namespace else { return }
            try await store.client.setDeploymentPaused(
                namespace: ns, name: tab.name, paused: !isPaused)
        }
        ActionButton("Rollback…", icon: "arrow.uturn.backward") {
            showRollback = true
        }
    }

    // MARK: StatefulSet

    @ViewBuilder private var statefulSetActions: some View {
        ActionButton("Scale…", icon: "arrow.up.and.down") { showScale = true }
        ActionButton("Restart", icon: "arrow.clockwise") {
            try await store.client.rolloutRestart(
                group: tab.resource.group, version: tab.resource.version,
                plural: tab.resource.name, namespace: tab.namespace, name: tab.name)
        }
    }

    // MARK: DaemonSet

    @ViewBuilder private var daemonSetActions: some View {
        ActionButton("Restart", icon: "arrow.clockwise") {
            try await store.client.rolloutRestart(
                group: tab.resource.group, version: tab.resource.version,
                plural: tab.resource.name, namespace: tab.namespace, name: tab.name)
        }
    }

    // MARK: ReplicaSet

    @ViewBuilder private var replicaSetActions: some View {
        ActionButton("Scale…", icon: "arrow.up.and.down") { showScale = true }
    }

    // MARK: Node

    @ViewBuilder private var nodeActions: some View {
        let unschedulable = object.raw["spec"]?["unschedulable"]?.boolValue ?? false
        ActionButton(unschedulable ? "Uncordon" : "Cordon",
                     icon: unschedulable ? "play.circle" : "pause.circle") {
            try await store.client.setNodeCordon(name: tab.name, unschedulable: !unschedulable)
        }
        ActionButton("Drain…", icon: "arrow.up.bin", role: .destructive) {
            showDrainProgress = true
        }
    }

    // MARK: CronJob

    @ViewBuilder private var cronJobActions: some View {
        ActionButton("Trigger now", icon: "play.circle.fill") {
            guard let ns = tab.namespace else { return }
            _ = try await store.client.triggerCronJob(namespace: ns, name: tab.name)
        }
        let suspended = object.raw["spec"]?["suspend"]?.boolValue ?? false
        ActionButton(suspended ? "Resume" : "Suspend",
                     icon: suspended ? "play.fill" : "pause.fill") {
            guard let ns = tab.namespace else { return }
            try await store.client.setCronJobSuspended(
                namespace: ns, name: tab.name, suspended: !suspended)
        }
    }

    // MARK: Job

    @ViewBuilder private var jobActions: some View {
        ActionButton("Delete", icon: "trash", role: .destructive) {
            confirmingDestructive("Delete Job \(tab.name)?") {
                try await store.client.delete(
                    group: tab.resource.group, version: tab.resource.version,
                    plural: tab.resource.name,
                    namespace: tab.namespace, name: tab.name)
            }
        }
    }

    // MARK: Service

    @ViewBuilder private var serviceActions: some View {
        let ports = (object.raw["spec"]?["ports"]?.arrayValue ?? [])
            .compactMap { $0["port"]?.intValue.map(Int.init) }
        if let firstPort = ports.first {
            ActionButton("Copy port-forward", icon: "arrow.up.left.and.arrow.down.right") {
                let ns = tab.namespace ?? "default"
                copy("kubectl -n \(ns) port-forward svc/\(tab.name) \(firstPort):\(firstPort)")
            }
        }
        if let clusterIP = object.raw["spec"]?["clusterIP"]?.stringValue, !clusterIP.isEmpty {
            ActionButton("Copy ClusterIP", icon: "doc.on.doc") {
                copy(clusterIP)
            }
        }
        if let ingress = object.raw["status"]?["loadBalancer"]?["ingress"]?[0],
           let host = ingress["hostname"]?.stringValue ?? ingress["ip"]?.stringValue {
            ActionButton("Open URL", icon: "globe") {
                if let url = URL(string: "http://\(host)") {
                    NSWorkspace.shared.open(url)
                }
            }
        }
    }

    // MARK: Ingress

    @ViewBuilder private var ingressActions: some View {
        let rules = object.raw["spec"]?["rules"]?.arrayValue ?? []
        if let host = rules.first?["host"]?.stringValue, !host.isEmpty {
            ActionButton("Open URL", icon: "globe") {
                if let url = URL(string: "https://\(host)") { NSWorkspace.shared.open(url) }
            }
        }
    }

    // MARK: Secret/ConfigMap

    @ViewBuilder private var configActions: some View {
        // Most of the work happens in the Data tab — but a quick "duplicate"
        // is handy for forking configs.
        EmptyView()
    }

    // MARK: Generic

    @ViewBuilder private var genericActions: some View {
        ActionButton("Delete", icon: "trash", role: .destructive) {
            confirmingDestructive("Delete \(tab.kind) \(tab.name)?") {
                try await store.client.delete(
                    group: tab.resource.group, version: tab.resource.version,
                    plural: tab.resource.name,
                    namespace: tab.namespace, name: tab.name)
            }
        }
    }

    // MARK: Reusable buttons

    @ViewBuilder private var copyPortForwardButton: some View {
        ActionButton("Copy port-forward", icon: "arrow.up.left.and.arrow.down.right") {
            let ns = tab.namespace ?? "default"
            let ports = (object.raw["spec"]?["containers"]?.arrayValue ?? [])
                .flatMap { ($0["ports"]?.arrayValue ?? []) }
                .compactMap { $0["containerPort"]?.intValue.map(Int.init) }
            let port = ports.first ?? 8080
            copy("kubectl -n \(ns) port-forward pod/\(tab.name) \(port):\(port)")
        }
    }

    @ViewBuilder private var copyShellCommandButton: some View {
        ActionButton("Copy kubectl exec", icon: "terminal") {
            let ns = tab.namespace ?? "default"
            copy("kubectl -n \(ns) exec -it \(tab.name) -- sh")
        }
    }

    @ViewBuilder private var copyLogsCommandButton: some View {
        ActionButton("Copy kubectl logs", icon: "text.alignleft") {
            let ns = tab.namespace ?? "default"
            copy("kubectl -n \(ns) logs -f \(tab.name)")
        }
    }

    // MARK: - Action runner

    private func confirmingDestructive(_ prompt: String, _ work: @escaping () async throws -> Void) {
        let alert = NSAlert()
        alert.messageText = prompt
        alert.alertStyle = .warning
        alert.addButton(withTitle: "Yes")
        alert.addButton(withTitle: "Cancel")
        let response = alert.runModal()
        guard response == .alertFirstButtonReturn else { return }
        Task {
            await runner({ try await work(); return true }, success: "Done")
        }
    }

    private func run(_ work: @escaping () async throws -> Void, success: String) async {
        await runner({ try await work(); return true }, success: success)
    }

    private func runner(_ work: @escaping () async throws -> Bool, success: String) async {
        processing = true
        message = nil
        do {
            _ = try await work()
            await flashMessage(success, error: false)
        } catch {
            await flashMessage("\(error)", error: true)
        }
        processing = false
    }

    private func deletePod() async throws {
        try await store.client.delete(
            group: tab.resource.group, version: tab.resource.version,
            plural: tab.resource.name,
            namespace: tab.namespace, name: tab.name)
    }

    private func complete(_ result: Result<KubernetesObject, Error>, success: String) async {
        switch result {
        case .success: await flashMessage(success, error: false)
        case .failure(let err): await flashMessage("\(err)", error: true)
        }
    }

    private func flashMessage(_ text: String, error: Bool) async {
        isError = error
        message = text
        try? await Task.sleep(nanoseconds: 2_500_000_000)
        if message == text { message = nil }
    }

    private func copy(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        Task { await flashMessage("Copied", error: false) }
    }
}

// MARK: - Small reusable bits

struct ActionButton: View {
    let label: String
    let icon: String
    let role: ButtonRole?
    let work: () async throws -> Void
    let sync: (() -> Void)?

    init(_ label: String, icon: String, role: ButtonRole? = nil,
         _ work: @escaping () async throws -> Void) {
        self.label = label
        self.icon = icon
        self.role = role
        self.work = work
        self.sync = nil
    }

    init(_ label: String, icon: String, role: ButtonRole? = nil,
         _ sync: @escaping () -> Void) {
        self.label = label
        self.icon = icon
        self.role = role
        self.sync = sync
        self.work = {}
    }

    var body: some View {
        Button(role: role) {
            if let s = sync { s() }
            else { Task { try? await work() } }
        } label: {
            Label(label, systemImage: icon)
                .labelStyle(.titleAndIcon)
        }
        .controlSize(.small)
    }
}

struct ActionDivider: View {
    var body: some View {
        Divider().frame(height: 14).padding(.horizontal, 2)
    }
}

// MARK: - Scale sheet

struct ScaleSheet: View {
    let tab: TabSession
    let currentReplicas: Int
    let onComplete: (Result<KubernetesObject, Error>) async -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(ClusterStore.self) private var store

    @State private var replicas: Int = 1
    @State private var applying = false
    @State private var error: String?

    init(tab: TabSession, currentReplicas: Int,
         onComplete: @escaping (Result<KubernetesObject, Error>) async -> Void) {
        self.tab = tab
        self.currentReplicas = currentReplicas
        self.onComplete = onComplete
        self._replicas = State(initialValue: currentReplicas)
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Scale \(tab.kind) `\(tab.name)`").font(.headline)
            Text("Currently \(currentReplicas) replicas.")
                .font(.caption).foregroundStyle(.secondary)

            HStack {
                Text("Desired replicas")
                Spacer()
                Stepper(value: $replicas, in: 0...200) {
                    Text("\(replicas)")
                        .monospacedDigit()
                        .frame(width: 40, alignment: .trailing)
                }
            }

            if let error {
                Text(error).foregroundStyle(.red).font(.caption.monospaced()).lineLimit(3)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Apply") { Task { await apply() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return)
                    .disabled(applying || replicas == currentReplicas)
            }
        }
        .padding()
        .frame(width: 380)
    }

    private func apply() async {
        applying = true; error = nil
        defer { applying = false }
        do {
            let result = try await store.client.scale(
                group: tab.resource.group,
                version: tab.resource.version,
                plural: tab.resource.name,
                namespace: tab.namespace,
                name: tab.name,
                replicas: replicas)
            dismiss()
            await onComplete(.success(result))
        } catch {
            self.error = "\(error)"
            await onComplete(.failure(error))
        }
    }
}

// MARK: - Rollback sheet

struct RollbackSheet: View {
    let tab: TabSession
    let onComplete: (Result<KubernetesObject, Error>) async -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(ClusterStore.self) private var store

    @State private var revisions: [KubeClient.DeploymentRevision] = []
    @State private var selected: Int?
    @State private var loading = true
    @State private var applying = false
    @State private var error: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Rollback `\(tab.name)`").font(.headline)
            if loading {
                ProgressView().controlSize(.small)
            } else if revisions.count <= 1 {
                Text("No previous revisions available.")
                    .foregroundStyle(.secondary).font(.callout)
            } else {
                Text("Choose a revision to roll back to.")
                    .font(.caption).foregroundStyle(.secondary)
                List(selection: $selected) {
                    ForEach(revisions) { rev in
                        VStack(alignment: .leading, spacing: 2) {
                            HStack {
                                Text("Revision \(rev.revision)")
                                    .font(.system(.callout, design: .monospaced).weight(.medium))
                                if rev.revision == currentRevision {
                                    Text("current")
                                        .font(.caption2)
                                        .padding(.horizontal, 5).padding(.vertical, 1)
                                        .background(Color.accentColor.opacity(0.2),
                                                    in: Capsule())
                                }
                            }
                            if let img = rev.primaryImage {
                                Text(img).font(.caption.monospaced()).foregroundStyle(.secondary)
                            }
                            if let c = rev.changeCause {
                                Text(c).font(.caption2).foregroundStyle(.secondary)
                            }
                        }
                        .padding(.vertical, 2)
                        .tag(rev.revision)
                    }
                }
                .frame(height: 240)
            }

            if let error {
                Text(error).foregroundStyle(.red).font(.caption.monospaced()).lineLimit(3)
            }

            HStack {
                Button("Cancel") { dismiss() }
                Spacer()
                Button("Rollback") { Task { await apply() } }
                    .buttonStyle(.borderedProminent)
                    .keyboardShortcut(.return)
                    .disabled(applying || selected == nil || selected == currentRevision)
            }
        }
        .padding()
        .frame(width: 520)
        .task { await load() }
    }

    private var currentRevision: Int? {
        revisions.max(by: { $0.revision < $1.revision })?.revision
    }

    private func load() async {
        guard let ns = tab.namespace else { return }
        do {
            revisions = try await store.client.deploymentRevisions(
                namespace: ns, deployment: tab.name)
            // Default selection: the revision *before* the current one.
            if revisions.count >= 2 { selected = revisions[1].revision }
        } catch {
            self.error = "\(error)"
        }
        loading = false
    }

    private func apply() async {
        guard let ns = tab.namespace,
              let revNum = selected,
              let rev = revisions.first(where: { $0.revision == revNum }) else { return }
        applying = true; error = nil
        defer { applying = false }
        do {
            let result = try await store.client.rollbackDeployment(
                namespace: ns, name: tab.name, toRevision: rev)
            dismiss()
            await onComplete(.success(result))
        } catch {
            self.error = "\(error)"
            await onComplete(.failure(error))
        }
    }
}

// MARK: - Drain progress sheet

struct DrainProgressSheet: View {
    let nodeName: String
    @Environment(\.dismiss) private var dismiss
    @Environment(ClusterStore.self) private var store

    @State private var lines: [String] = []
    @State private var finished = false
    @State private var failed = false
    @State private var task: Task<Void, Never>?

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Drain `\(nodeName)`").font(.headline)
            Text("Cordons the node, then evicts pods one by one. Skips DaemonSet-owned and mirror pods.")
                .font(.caption).foregroundStyle(.secondary)

            ScrollViewReader { proxy in
                ScrollView {
                    VStack(alignment: .leading, spacing: 2) {
                        ForEach(Array(lines.enumerated()), id: \.offset) { i, line in
                            Text(line).font(.caption.monospaced()).id(i)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(8)
                }
                .background(Color.black.opacity(0.04), in: RoundedRectangle(cornerRadius: 4))
                .frame(height: 220)
                .onChange(of: lines.count) { _, n in
                    if n > 0 { proxy.scrollTo(n - 1, anchor: .bottom) }
                }
            }

            HStack {
                if !finished && !failed {
                    Button("Cancel") {
                        task?.cancel()
                        dismiss()
                    }
                } else {
                    Button("Close") { dismiss() }
                        .keyboardShortcut(.defaultAction)
                }
                Spacer()
                if !finished && !failed {
                    ProgressView().controlSize(.small)
                }
            }
        }
        .padding()
        .frame(width: 540)
        .task { await runDrain() }
    }

    private func runDrain() async {
        task = Task {
            do {
                for try await event in store.client.drainNode(name: nodeName) {
                    if Task.isCancelled { break }
                    switch event {
                    case .cordoned:
                        await append("• cordoned \(nodeName)")
                    case .skipping(let pod, let reason):
                        await append("• skipping \(pod) (\(reason))")
                    case .evicting(let pod, let i, let total):
                        await append("• evicting \(pod)  (\(i)/\(total))…")
                    case .evicted(let pod):
                        await append("  ↳ evicted \(pod)")
                    case .failed(let pod, let err):
                        await append("  ✗ failed \(pod): \(err)")
                    case .finished:
                        await MainActor.run {
                            self.lines.append("• drain complete")
                            self.finished = true
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    self.lines.append("✗ \(error)")
                    self.failed = true
                }
            }
        }
    }

    private func append(_ s: String) async {
        await MainActor.run { lines.append(s) }
    }
}
