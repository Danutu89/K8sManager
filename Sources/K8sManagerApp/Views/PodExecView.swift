import SwiftUI
import KubeClient

struct PodExecView: View {
    let tab: TabSession
    let namespace: String
    let pod: String

    @Environment(ClusterStore.self) private var store

    var body: some View {
        @Bindable var state = tab.execState

        VStack(spacing: 0) {
            HStack(spacing: 8) {
                if !state.containers.isEmpty {
                    Picker("Container", selection: Binding(
                        get: { state.selectedContainer ?? state.containers.first ?? "" },
                        set: { state.selectedContainer = $0 }
                    )) {
                        ForEach(state.containers, id: \.self) { Text($0).tag($0) }
                    }
                    .frame(width: 220).labelsHidden()
                }
                TextField("Shell command", text: $state.shell)
                    .frame(width: 140)
                Button(state.session == nil ? "Connect" : "Disconnect") {
                    if state.session == nil { connect() } else { disconnect() }
                }
                .disabled(state.connecting)
                if state.connecting { ProgressView().scaleEffect(0.6) }
                Spacer()
                if let err = state.error {
                    Text(err).font(.caption).foregroundStyle(.red).lineLimit(1)
                }
            }
            .padding(8)
            Divider()

            TerminalRepresentable(
                state: state,
                onInput: { data in state.session?.send(data) },
                onResize: { cols, rows in state.session?.resize(cols: cols, rows: rows) }
            )
        }
        .task {
            if state.containers.isEmpty {
                if let cs = try? await store.client.podContainers(namespace: namespace, pod: pod) {
                    await MainActor.run {
                        tab.execState.containers = cs
                        if tab.execState.selectedContainer == nil { tab.execState.selectedContainer = cs.first }
                    }
                }
            }
        }
    }

    private func connect() {
        let state = tab.execState
        guard state.session == nil else { return }
        state.connecting = true
        state.error = nil
        let ns = namespace
        let podName = pod
        let container = state.selectedContainer
        let cmd = state.shell.isEmpty ? "sh" : state.shell
        let client = store.client

        Task {
            do {
                let ws = try await client.exec(
                    namespace: ns, pod: podName, container: container,
                    command: [cmd], tty: true)
                await MainActor.run {
                    state.session = ws
                    state.connecting = false
                    state.feed("Connected to \(podName)\r\n")
                }
                state.pumpTask = Task {
                    for await frame in ws.output {
                        switch frame {
                        case .stdout(let d), .stderr(let d):
                            await MainActor.run { state.feed(d) }
                        case .error(let m):
                            await MainActor.run { state.feed("\r\n[error: \(m)]\r\n") }
                        case .closed:
                            await MainActor.run {
                                state.feed("\r\n[session closed]\r\n")
                                state.session = nil
                            }
                        }
                    }
                }
            } catch {
                await MainActor.run {
                    state.error = "\(error)"
                    state.connecting = false
                }
            }
        }
    }

    private func disconnect() {
        let state = tab.execState
        state.pumpTask?.cancel()
        let s = state.session
        state.session = nil
        Task { await s?.close() }
    }
}
