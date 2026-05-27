import SwiftUI
import KubeClient

struct DataEditorView: View {
    enum Mode { case secret, configMap }

    let tab: TabSession
    let mode: Mode
    let object: KubernetesObject

    @Environment(ClusterStore.self) private var store

    var body: some View {
        @Bindable var state = tab.dataState

        VStack(spacing: 0) {
            toolbar(state: state)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
            Divider()
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 10) {
                    if state.entries.isEmpty {
                        empty
                    } else {
                        ForEach($state.entries) { $entry in
                            DataEntryRow(
                                entry: $entry,
                                mode: mode,
                                revealedGlobally: state.revealAll,
                                onDelete: { delete(entry, state: state) },
                                onCopy: { copyValue(entry, state: state) })
                        }
                    }
                    addButton(state: state)
                }
                .padding(12)
            }
        }
        .onAppear { load(state: state, force: true) }
        .onChange(of: object.id) { _, _ in load(state: state, force: true) }
        .onChange(of: object.resourceVersion ?? "") { _, _ in
            if !isDirty(state: state) { load(state: state, force: true) }
        }
    }

    // MARK: - Toolbar

    @ViewBuilder
    private func toolbar(state: DataTabState) -> some View {
        @Bindable var state = state
        HStack(spacing: 10) {
            if mode == .secret {
                Toggle(isOn: $state.revealAll) {
                    Label(state.revealAll ? "Hide values" : "Reveal values",
                          systemImage: state.revealAll ? "eye.slash" : "eye")
                }
                .toggleStyle(.button)
                .controlSize(.small)
            }
            if let secretType = object.raw["type"]?.stringValue, mode == .secret {
                Text(secretType)
                    .font(.caption.monospaced())
                    .padding(.horizontal, 6).padding(.vertical, 2)
                    .background(Color.secondary.opacity(0.15), in: RoundedRectangle(cornerRadius: 4))
            }
            Spacer()
            if let n = state.notice {
                Text(n).font(.caption).foregroundStyle(.green).lineLimit(1)
            }
            if let err = state.error {
                Text(err)
                    .font(.caption.monospaced()).foregroundStyle(.red)
                    .lineLimit(2).help(err)
            }
            Button { load(state: state, force: true) } label: {
                Label("Reset", systemImage: "arrow.uturn.backward")
            }
            .disabled(state.applying || !isDirty(state: state))

            Button {
                Task { await apply(state: state) }
            } label: {
                if state.applying { ProgressView().controlSize(.small) }
                else { Label("Apply", systemImage: "checkmark.circle.fill") }
            }
            .buttonStyle(.borderedProminent)
            .keyboardShortcut("s", modifiers: .command)
            .disabled(state.applying || !isDirty(state: state))
        }
    }

    @ViewBuilder private var empty: some View {
        VStack(spacing: 8) {
            Image(systemName: "tray").font(.largeTitle).foregroundStyle(.secondary)
            Text("No entries").font(.headline)
            Text(mode == .secret
                 ? "This Secret has no `data`. Add one to get started."
                 : "This ConfigMap has no `data`. Add one to get started.")
                .font(.caption).foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 24)
    }

    @ViewBuilder
    private func addButton(state: DataTabState) -> some View {
        @Bindable var state = state
        Button {
            state.entries.append(DataEntry(
                key: uniqueNewKey(in: state),
                value: "",
                isBinary: false,
                binaryBase64: ""))
        } label: {
            Label("Add entry", systemImage: "plus.circle")
        }
        .buttonStyle(.borderless)
        .padding(.top, 6)
    }

    // MARK: - Helpers

    private func isDirty(state: DataTabState) -> Bool {
        if state.entries.count != state.snapshot.count { return true }
        let a = state.entries.sorted { $0.key < $1.key }
        let b = state.snapshot.sorted { $0.key < $1.key }
        for (x, y) in zip(a, b) {
            if x.key != y.key || x.value != y.value || x.binaryBase64 != y.binaryBase64 { return true }
        }
        return false
    }

    private func load(state: DataTabState, force: Bool) {
        guard force || state.lastObjectID != object.id else { return }
        var loaded: [DataEntry] = []
        let dataField = object.raw["data"]?.objectValue ?? [:]
        for (key, jv) in dataField.sorted(by: { $0.key < $1.key }) {
            let raw = jv.stringValue ?? ""
            switch mode {
            case .secret:
                if let decoded = Data(base64Encoded: raw) {
                    if let text = String(data: decoded, encoding: .utf8) {
                        loaded.append(DataEntry(key: key, value: text, isBinary: false, binaryBase64: raw, byteCount: decoded.count))
                    } else {
                        loaded.append(DataEntry(key: key, value: "", isBinary: true, binaryBase64: raw, byteCount: decoded.count))
                    }
                } else {
                    loaded.append(DataEntry(key: key, value: raw, isBinary: false, binaryBase64: raw, byteCount: raw.utf8.count))
                }
            case .configMap:
                loaded.append(DataEntry(key: key, value: raw, isBinary: false, binaryBase64: "", byteCount: raw.utf8.count))
            }
        }
        if mode == .configMap {
            let binData = object.raw["binaryData"]?.objectValue ?? [:]
            for (key, jv) in binData.sorted(by: { $0.key < $1.key }) {
                let raw = jv.stringValue ?? ""
                let size = Data(base64Encoded: raw)?.count ?? 0
                loaded.append(DataEntry(key: key, value: "", isBinary: true, binaryBase64: raw, byteCount: size))
            }
        }
        state.entries = loaded
        state.snapshot = loaded
        state.lastObjectID = object.id
    }

    private func apply(state: DataTabState) async {
        state.applying = true; state.error = nil; state.notice = nil
        defer { state.applying = false }
        do {
            var dataMap: [String: String] = [:]
            var binaryDataMap: [String: String] = [:]
            for e in state.entries {
                let k = e.key.trimmingCharacters(in: .whitespaces)
                guard !k.isEmpty else { continue }
                if mode == .secret {
                    dataMap[k] = e.isBinary ? e.binaryBase64 : Data(e.value.utf8).base64EncodedString()
                } else {
                    if e.isBinary { binaryDataMap[k] = e.binaryBase64 }
                    else { dataMap[k] = e.value }
                }
            }
            let original = try JSONEncoder().encode(object)
            guard var dict = try JSONSerialization.jsonObject(with: original) as? [String: Any] else {
                throw KubeError.decodeError("could not deserialize object")
            }
            dict["data"] = dataMap
            if mode == .secret {
                dict.removeValue(forKey: "stringData")
            } else {
                if binaryDataMap.isEmpty { dict.removeValue(forKey: "binaryData") }
                else { dict["binaryData"] = binaryDataMap }
            }
            let body = try JSONSerialization.data(withJSONObject: dict, options: [])
            _ = try await store.client.update(
                group: tab.resource.group, version: tab.resource.version, plural: tab.resource.name,
                namespace: tab.namespace, name: tab.name, bodyJSON: body)
            state.notice = "Applied"
        } catch {
            state.error = "\(error)"
        }
    }

    private func delete(_ entry: DataEntry, state: DataTabState) {
        state.entries.removeAll { $0.id == entry.id }
    }

    private func copyValue(_ entry: DataEntry, state: DataTabState) {
        let s = entry.isBinary ? entry.binaryBase64 : entry.value
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(s, forType: .string)
        state.notice = "Copied \(entry.key)"
        let k = entry.key
        Task {
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            await MainActor.run {
                if state.notice == "Copied \(k)" { state.notice = nil }
            }
        }
    }

    private func uniqueNewKey(in state: DataTabState) -> String {
        let base = "new-key"
        if !state.entries.contains(where: { $0.key == base }) { return base }
        var i = 2
        while state.entries.contains(where: { $0.key == "\(base)-\(i)" }) { i += 1 }
        return "\(base)-\(i)"
    }
}

// MARK: - Model

struct DataEntry: Identifiable, Equatable {
    let id: UUID
    var key: String
    var value: String
    var isBinary: Bool
    var binaryBase64: String
    var byteCount: Int

    init(id: UUID = UUID(), key: String, value: String, isBinary: Bool, binaryBase64: String, byteCount: Int = 0) {
        self.id = id; self.key = key; self.value = value
        self.isBinary = isBinary; self.binaryBase64 = binaryBase64; self.byteCount = byteCount
    }
}

// MARK: - Row (same as before)

struct DataEntryRow: View {
    @Binding var entry: DataEntry
    let mode: DataEditorView.Mode
    let revealedGlobally: Bool
    let onDelete: () -> Void
    let onCopy: () -> Void

    @State private var localReveal: Bool = false
    @FocusState private var keyFocused: Bool

    private var revealed: Bool {
        mode == .configMap || revealedGlobally || localReveal
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                TextField("key", text: $entry.key)
                    .textFieldStyle(.plain)
                    .font(.system(.callout, design: .monospaced).weight(.medium))
                    .focused($keyFocused)
                    .padding(.horizontal, 6).padding(.vertical, 4)
                    .background(
                        RoundedRectangle(cornerRadius: 4)
                            .fill(Color.secondary.opacity(keyFocused ? 0.18 : 0.10)))
                    .frame(maxWidth: 380, alignment: .leading)
                if entry.isBinary {
                    Text("binary · \(formatBytes(entry.byteCount))")
                        .font(.caption.monospaced())
                        .foregroundStyle(.secondary)
                }
                Spacer()
                if mode == .secret && !entry.isBinary {
                    Button { localReveal.toggle() } label: {
                        Image(systemName: revealed ? "eye.fill" : "eye.slash")
                    }
                    .buttonStyle(.borderless)
                    .help(revealed ? "Hide" : "Reveal")
                }
                Button(action: onCopy) { Image(systemName: "doc.on.doc") }
                    .buttonStyle(.borderless).help("Copy value")
                Button(role: .destructive, action: onDelete) { Image(systemName: "trash") }
                    .buttonStyle(.borderless).help("Delete")
            }

            if entry.isBinary {
                HStack(spacing: 6) {
                    Image(systemName: "doc.zipper").foregroundStyle(.secondary)
                    Text("Not editable as text. Use the YAML tab to replace the base64 payload.")
                        .font(.caption).foregroundStyle(.secondary)
                }
                .padding(8)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.25)))
            } else if revealed {
                ValueEditor(text: $entry.value)
            } else {
                Text(String(repeating: "•", count: min(max(entry.value.count, 1), 32)))
                    .font(.system(.callout, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(8)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(RoundedRectangle(cornerRadius: 4).fill(Color.secondary.opacity(0.08)))
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 6)
                .fill(Color(NSColor.controlBackgroundColor))
                .shadow(color: .black.opacity(0.04), radius: 1, y: 0.5))
        .overlay(
            RoundedRectangle(cornerRadius: 6)
                .strokeBorder(Color.secondary.opacity(0.15)))
    }

    private func formatBytes(_ n: Int) -> String {
        if n < 1024 { return "\(n) B" }
        if n < 1024 * 1024 { return String(format: "%.1f KB", Double(n) / 1024) }
        return String(format: "%.2f MB", Double(n) / 1024 / 1024)
    }
}

private struct ValueEditor: View {
    @Binding var text: String

    var body: some View {
        let lineCount = max(1, text.components(separatedBy: "\n").count)
        let approxHeight: CGFloat = CGFloat(min(max(lineCount, 1), 25)) * 16 + 16
        TextEditor(text: $text)
            .font(.system(.callout, design: .monospaced))
            .scrollContentBackground(.hidden)
            .background(Color(NSColor.textBackgroundColor))
            .frame(minHeight: 36, idealHeight: approxHeight, maxHeight: 480)
            .padding(4)
            .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.secondary.opacity(0.25)))
    }
}
