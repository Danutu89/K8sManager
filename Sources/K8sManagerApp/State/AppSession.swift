import Foundation
import Observation
import KubeClient

/// Top-level app state. Owns one or more ``ClusterStore`` instances —
/// switching context activates the cached store, so tabs and pinned items
/// survive the round-trip.
@Observable
@MainActor
final class AppSession {
    var availableContexts: [String] = []
    var connectError: String?
    var commandPaletteOpen: Bool = false

    private(set) var storesByContext: [String: ClusterStore] = [:]
    var activeContextName: String?

    var store: ClusterStore? {
        guard let n = activeContextName else { return nil }
        return storesByContext[n]
    }

    init() {
        loadContextsFromDefaultKubeconfig()
    }

    func loadContextsFromDefaultKubeconfig() {
        do {
            let cfg = try Kubeconfig.loadDefault()
            availableContexts = cfg.contexts.map { $0.name }
            if let first = availableContexts.first(where: { $0 == cfg.currentContext }) ?? availableContexts.first {
                connect(contextName: first)
            }
        } catch {
            connectError = "Could not load kubeconfig: \(error)"
        }
    }

    func connect(contextName: String) {
        connectError = nil
        if storesByContext[contextName] != nil {
            // Already connected — just activate.
            activeContextName = contextName
            return
        }
        Task {
            do {
                let client = try KubeClient.fromDefaultKubeconfig(contextName: contextName)
                let newStore = ClusterStore(client: client)
                storesByContext[contextName] = newStore
                activeContextName = contextName
                await newStore.bootstrap()
            } catch {
                connectError = "\(error)"
            }
        }
    }

    func disconnect(contextName: String) {
        Task {
            if let store = storesByContext[contextName] {
                await store.tearDown()
            }
            storesByContext.removeValue(forKey: contextName)
            if activeContextName == contextName {
                activeContextName = storesByContext.keys.first
            }
        }
    }
}
