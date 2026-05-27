import Foundation
import KubeClient

/// Stable reference to an object across watches — what we save in pinned
/// and recent lists.
struct ObjectRef: Codable, Hashable, Identifiable {
    var group: String
    var version: String
    var plural: String
    var kind: String
    var namespace: String?
    var name: String

    var id: String {
        "\(group)/\(version)/\(plural)/\(namespace ?? "")/\(name)"
    }

    static func make(resource: APIResource, object: KubernetesObject) -> ObjectRef {
        ObjectRef(
            group: resource.group, version: resource.version, plural: resource.name,
            kind: object.kind ?? resource.kind,
            namespace: object.namespace,
            name: object.name ?? "")
    }
}

/// User-defined favorites + auto-tracked recent items, persisted per-cluster.
struct WorkspaceState: Codable {
    var pinned: [ObjectRef] = []
    var recent: [ObjectRef] = []
    var namespaces: [String] = []  // selected namespaces ([] = all)

    static let recentLimit = 12
}

enum WorkspaceStore {
    private static func key(for context: String) -> String {
        "k8smanager.workspace.\(context)"
    }

    static func load(context: String) -> WorkspaceState {
        guard let data = UserDefaults.standard.data(forKey: key(for: context)),
              let state = try? JSONDecoder().decode(WorkspaceState.self, from: data) else {
            return WorkspaceState()
        }
        return state
    }

    static func save(_ state: WorkspaceState, for context: String) {
        guard let data = try? JSONEncoder().encode(state) else { return }
        UserDefaults.standard.set(data, forKey: key(for: context))
    }
}
