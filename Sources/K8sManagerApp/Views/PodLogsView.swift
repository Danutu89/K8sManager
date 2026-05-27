import SwiftUI
import AppKit
import KubeClient

struct PodLogsView: View {
    let tab: TabSession
    let namespace: String
    let pod: String

    @Environment(ClusterStore.self) private var store

    var body: some View {
        @Bindable var state = tab.logsState

        VStack(spacing: 0) {
            toolbar(state: state)
            Divider()
            LogsScrollRepresentable(holder: state.holder)
                .background(Color(NSColor.textBackgroundColor))
        }
        .task {
            await ensureContainers(state: state)
            if !state.holder.hasContent {
                await reload(state: state)
            }
        }
    }

    @ViewBuilder
    private func toolbar(state: LogsTabState) -> some View {
        @Bindable var state = state
        HStack(spacing: 8) {
            if !state.containers.isEmpty {
                Picker("Container", selection: Binding(
                    get: { state.selectedContainer ?? state.containers.first ?? "" },
                    set: { state.selectedContainer = $0; Task { await reload(state: state) } }
                )) {
                    ForEach(state.containers, id: \.self) { Text($0).tag($0) }
                }
                .frame(width: 220)
                .labelsHidden()
            }

            Toggle("Follow", isOn: $state.follow)
                .toggleStyle(.button)
                .controlSize(.small)
                .onChange(of: state.follow) { _, _ in
                    Task { await reload(state: state) }
                }

            Button {
                Task {
                    state.tailLines = min(state.tailLines * 2, 50_000)
                    await reload(state: state)
                }
            } label: {
                Label("Load older", systemImage: "arrow.up.to.line")
            }
            .help("Showing last \(state.tailLines) lines. Click to load more.")

            Spacer()

            if state.loading {
                ProgressView().controlSize(.small)
            }
            if !state.holder.stayAtBottom && state.follow {
                Button {
                    state.holder.jumpToTail()
                } label: {
                    Label("Jump to tail", systemImage: "arrow.down.to.line")
                }
                .controlSize(.small)
            }
            Button {
                state.holder.clear()
            } label: {
                Label("Clear", systemImage: "trash")
            }
        }
        .padding(8)
    }

    // MARK: - Loading

    private func ensureContainers(state: LogsTabState) async {
        if !state.containers.isEmpty { return }
        do {
            let cs = try await store.client.podContainers(namespace: namespace, pod: pod)
            state.containers = cs
            if state.selectedContainer == nil { state.selectedContainer = cs.first }
        } catch {
            state.error = "\(error)"
        }
    }

    /// Snapshot all at once, then start following. The chunked-follow path
    /// the old viewer used was responsible for the "scrolls down while it
    /// loads" jankiness — this delivers a complete snapshot first.
    private func reload(state: LogsTabState) async {
        state.task?.cancel()
        state.task = nil
        state.error = nil
        state.loading = true
        defer { state.loading = false }

        let client = store.client
        let container = state.selectedContainer
        let following = state.follow
        let tail = state.tailLines
        let ns = namespace
        let pod = self.pod
        let holder = state.holder

        // Phase 1: snapshot
        var snapshot = ""
        do {
            let stream = client.streamPodLogs(
                namespace: ns, pod: pod, container: container,
                follow: false, tailLines: tail)
            for try await chunk in stream {
                if Task.isCancelled { return }
                if let s = String(data: chunk, encoding: .utf8) { snapshot += s }
            }
        } catch {
            state.error = "snapshot: \(error)"
        }
        holder.setSnapshot(snapshot)

        guard following else { return }

        let sinceTime = lastTimestamp(in: snapshot)

        // Phase 2: follow
        state.task = Task {
            let stream = client.streamPodLogs(
                namespace: ns, pod: pod, container: container,
                follow: true,
                tailLines: nil,
                sinceSeconds: sinceTime == nil ? 1 : nil,
                sinceTime: sinceTime)
            do {
                for try await chunk in stream {
                    if Task.isCancelled { break }
                    if let s = String(data: chunk, encoding: .utf8) {
                        await MainActor.run { holder.append(s) }
                    }
                }
            } catch {
                if !Task.isCancelled {
                    await MainActor.run { holder.append("\n[stream ended: \(error)]\n") }
                }
            }
        }
    }

    private func lastTimestamp(in snapshot: String) -> String? {
        guard !snapshot.isEmpty else { return nil }
        var i = snapshot.endIndex
        while i > snapshot.startIndex {
            i = snapshot.index(before: i)
            if snapshot[i] == "\n" {
                let after = snapshot.index(after: i)
                if after < snapshot.endIndex {
                    return parseTimestampPrefix(of: snapshot[after...])
                }
            }
        }
        return parseTimestampPrefix(of: snapshot[snapshot.startIndex...])
    }

    private func parseTimestampPrefix(of line: Substring) -> String? {
        guard let space = line.firstIndex(of: " ") else { return nil }
        let token = line[..<space]
        guard token.contains("T") else { return nil }
        return String(token)
    }
}
