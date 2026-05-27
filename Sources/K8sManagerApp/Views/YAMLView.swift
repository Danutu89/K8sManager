import SwiftUI
import KubeClient

struct YAMLView: View {
    let tab: TabSession
    let object: KubernetesObject

    @Environment(ClusterStore.self) private var store

    var body: some View {
        @Bindable var state = tab.yamlState

        VStack(spacing: 0) {
            toolbar(state: state)
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            Divider()
            CodeEditorView(
                text: Binding(
                    get: { state.draft },
                    set: { state.draft = $0 }
                ),
                isEditable: state.isEditing,
                holder: state.editorHolder)
        }
        .onAppear { sync(state: state, force: true) }
        .onChange(of: object.id) { _, _ in sync(state: state, force: true) }
        .onChange(of: object.resourceVersion ?? "") { _, _ in
            if !state.isEditing { sync(state: state, force: true) }
        }
    }

    @ViewBuilder
    private func toolbar(state: YAMLTabState) -> some View {
        HStack(spacing: 8) {
            if state.isEditing {
                Button(role: .cancel) {
                    state.isEditing = false
                    state.error = nil
                    sync(state: state, force: true)
                } label: {
                    Label("Cancel", systemImage: "xmark.circle")
                }
                Button {
                    Task { await apply(state: state) }
                } label: {
                    if state.applying {
                        ProgressView().controlSize(.small)
                    } else {
                        Label("Apply", systemImage: "checkmark.circle.fill")
                    }
                }
                .keyboardShortcut("s", modifiers: .command)
                .buttonStyle(.borderedProminent)
                .disabled(state.applying || state.draft == rendered)
            } else {
                Button {
                    state.isEditing = true
                    state.error = nil
                } label: {
                    Label("Edit", systemImage: "pencil")
                }
                Button {
                    NSPasteboard.general.clearContents()
                    NSPasteboard.general.setString(rendered, forType: .string)
                } label: {
                    Label("Copy", systemImage: "doc.on.doc")
                }
            }
            Spacer()
            if let err = state.error {
                Text(err)
                    .foregroundStyle(.red)
                    .font(.callout.monospaced())
                    .lineLimit(2)
                    .help(err)
            } else if state.isEditing {
                Text("⌘S to apply")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private var rendered: String {
        K8sYAMLEmitter.emit(object)
    }

    private func sync(state: YAMLTabState, force: Bool) {
        if force || state.lastObjectID != object.id {
            state.draft = rendered
            state.lastObjectID = object.id
        }
    }

    private func apply(state: YAMLTabState) async {
        state.applying = true
        state.error = nil
        defer { state.applying = false }
        do {
            _ = try await store.client.applyYAML(
                group: tab.resource.group,
                version: tab.resource.version,
                plural: tab.resource.name,
                namespace: tab.namespace,
                name: tab.name,
                yaml: state.draft)
            state.isEditing = false
        } catch {
            state.error = "\(error)"
        }
    }
}

// MARK: - Describe (unchanged from before)

struct DescribeView: View {
    let object: KubernetesObject

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                metaSection
                labelsSection(title: "Labels", pairs: object.labels)
                labelsSection(title: "Annotations", pairs: object.annotations)
                conditionsSection
                Text("Switch to the YAML tab for the full spec/status.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder private var metaSection: some View {
        section("Metadata") {
            row("Name", object.name ?? "—")
            row("Namespace", object.namespace ?? "cluster-scoped")
            row("Kind", object.kind ?? "—")
            row("API Version", object.apiVersion ?? "—")
            row("UID", object.uid ?? "—")
            row("Created", object.creationTimestamp ?? "—")
            row("Resource Version", object.resourceVersion ?? "—")
        }
    }

    @ViewBuilder
    private func labelsSection(title: String, pairs: [String: String]) -> some View {
        if !pairs.isEmpty {
            section(title) {
                ForEach(pairs.sorted(by: { $0.key < $1.key }), id: \.key) { k, v in
                    row(k, v)
                }
            }
        }
    }

    @ViewBuilder private var conditionsSection: some View {
        if let conds = object.raw["status"]?["conditions"]?.arrayValue, !conds.isEmpty {
            section("Conditions") {
                ForEach(Array(conds.enumerated()), id: \.offset) { _, c in
                    let type = c["type"]?.stringValue ?? "?"
                    let status = c["status"]?.stringValue ?? "?"
                    let reason = c["reason"]?.stringValue ?? ""
                    row("\(type)", "\(status) \(reason)")
                }
            }
        }
    }

    @ViewBuilder
    private func section<C: View>(_ title: String, @ViewBuilder content: () -> C) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title).font(.headline)
            content()
        }
    }

    private func row(_ k: String, _ v: String) -> some View {
        HStack(alignment: .top) {
            Text(k)
                .frame(width: 160, alignment: .leading)
                .foregroundStyle(.secondary)
            Text(v).textSelection(.enabled)
            Spacer()
        }
        .font(.system(.body, design: .monospaced))
    }
}
