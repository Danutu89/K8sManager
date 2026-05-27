import Foundation

public enum KubeError: Error, CustomStringConvertible {
    case contextNotFound(String)
    case clusterNotFound(String)
    case userNotFound(String)
    case noCredentials
    case invalidServerURL(String)
    case httpError(status: Int, body: String)
    case decodeError(String)

    public var description: String {
        switch self {
        case .contextNotFound(let n): return "context '\(n)' not found in kubeconfig"
        case .clusterNotFound(let n): return "cluster '\(n)' not found in kubeconfig"
        case .userNotFound(let n): return "user '\(n)' not found in kubeconfig"
        case .noCredentials: return "no usable credentials (cert+key, token, or basic auth)"
        case .invalidServerURL(let s): return "invalid server URL: \(s)"
        case .httpError(let s, let b): return "HTTP \(s): \(b)"
        case .decodeError(let m): return "decode error: \(m)"
        }
    }
}

/// A Kubernetes object as it comes off the wire. We keep the full payload as
/// `raw` JSON and surface the common metadata fields as conveniences. This
/// lets us handle CRDs without knowing their schema in advance.
public struct KubernetesObject: Codable, Sendable, Hashable, Identifiable {
    public let raw: JSONValue

    /// Stable identity from the apiserver. Falls back to namespace/name for
    /// objects mid-creation where UID hasn't been assigned yet.
    public var id: String {
        if let uid = uid { return uid }
        return "\(namespace ?? "_")/\(name ?? "_")"
    }

    public var apiVersion: String? { raw["apiVersion"]?.stringValue }
    public var kind: String? { raw["kind"]?.stringValue }
    public var name: String? { raw["metadata"]?["name"]?.stringValue }
    public var namespace: String? { raw["metadata"]?["namespace"]?.stringValue }
    public var uid: String? { raw["metadata"]?["uid"]?.stringValue }
    public var resourceVersion: String? { raw["metadata"]?["resourceVersion"]?.stringValue }
    public var creationTimestamp: String? { raw["metadata"]?["creationTimestamp"]?.stringValue }

    public var labels: [String: String] {
        raw["metadata"]?["labels"]?.objectValue?.compactMapValues { $0.stringValue } ?? [:]
    }
    public var annotations: [String: String] {
        raw["metadata"]?["annotations"]?.objectValue?.compactMapValues { $0.stringValue } ?? [:]
    }

    public init(from decoder: Decoder) throws {
        self.raw = try JSONValue(from: decoder)
    }

    public func encode(to encoder: Encoder) throws {
        try raw.encode(to: encoder)
    }

    public init(raw: JSONValue) { self.raw = raw }
}

public struct KubernetesList: Codable, Sendable {
    public let apiVersion: String?
    public let kind: String?
    public let metadata: ListMeta?
    public let items: [KubernetesObject]
}

public struct ListMeta: Codable, Sendable {
    public let resourceVersion: String?
    public let `continue`: String?
}

/// A watch event as delivered by the apiserver's `?watch=true` stream.
public struct WatchEvent: Codable, Sendable {
    public enum EventType: String, Codable, Sendable {
        case added = "ADDED"
        case modified = "MODIFIED"
        case deleted = "DELETED"
        case bookmark = "BOOKMARK"
        case error = "ERROR"
    }
    public let type: EventType
    public let object: KubernetesObject
}

/// A discovered API resource — used to enumerate everything the apiserver
/// can serve (built-ins plus CRDs).
public struct APIResource: Sendable, Hashable {
    public let group: String        // "" for core/v1
    public let version: String
    public let name: String         // plural (e.g. "pods", "deployments")
    public let kind: String         // "Pod", "Deployment"
    public let namespaced: Bool
    public let verbs: [String]

    public init(group: String, version: String, name: String, kind: String, namespaced: Bool, verbs: [String]) {
        self.group = group
        self.version = version
        self.name = name
        self.kind = kind
        self.namespaced = namespaced
        self.verbs = verbs
    }

    public var groupVersion: String {
        group.isEmpty ? version : "\(group)/\(version)"
    }
}
