import Foundation
import Yams

/// Minimal kubeconfig model. Covers what k3s/most real clusters actually use:
/// cluster CA (or inline data), client cert+key (or inline data), and bearer tokens.
/// Exec auth plugins (aws-iam-authenticator, gke-gcloud-auth-plugin, etc.) are
/// intentionally out of scope for v1 — k3s never uses them.
public struct Kubeconfig: Codable, Sendable {
    public let apiVersion: String?
    public let kind: String?
    public let clusters: [NamedCluster]
    public let users: [NamedUser]
    public let contexts: [NamedContext]
    public let currentContext: String

    enum CodingKeys: String, CodingKey {
        case apiVersion, kind, clusters, users, contexts
        case currentContext = "current-context"
    }

    public static func load(path: String) throws -> Kubeconfig {
        let expanded = (path as NSString).expandingTildeInPath
        let yaml = try String(contentsOfFile: expanded, encoding: .utf8)
        return try YAMLDecoder().decode(Kubeconfig.self, from: yaml)
    }

    public static func loadDefault() throws -> Kubeconfig {
        if let env = ProcessInfo.processInfo.environment["KUBECONFIG"], !env.isEmpty {
            // KUBECONFIG can be colon-separated; we honour the first entry. Real
            // merging is a project for another day.
            let first = env.split(separator: ":").first.map(String.init) ?? env
            return try load(path: first)
        }
        return try load(path: "~/.kube/config")
    }

    public func resolve(contextName: String? = nil) throws -> ResolvedContext {
        let name = contextName ?? currentContext
        guard let ctx = contexts.first(where: { $0.name == name })?.context else {
            throw KubeError.contextNotFound(name)
        }
        guard let cluster = clusters.first(where: { $0.name == ctx.cluster })?.cluster else {
            throw KubeError.clusterNotFound(ctx.cluster)
        }
        guard let user = users.first(where: { $0.name == ctx.user })?.user else {
            throw KubeError.userNotFound(ctx.user)
        }
        return ResolvedContext(name: name, cluster: cluster, user: user, namespace: ctx.namespace)
    }
}

public struct NamedCluster: Codable, Sendable {
    public let name: String
    public let cluster: Cluster
}

public struct Cluster: Codable, Sendable {
    public let server: String
    public let certificateAuthorityData: String?
    public let certificateAuthority: String?
    public let insecureSkipTlsVerify: Bool?

    enum CodingKeys: String, CodingKey {
        case server
        case certificateAuthorityData = "certificate-authority-data"
        case certificateAuthority = "certificate-authority"
        case insecureSkipTlsVerify = "insecure-skip-tls-verify"
    }
}

public struct NamedUser: Codable, Sendable {
    public let name: String
    public let user: User
}

public struct User: Codable, Sendable {
    public let clientCertificateData: String?
    public let clientKeyData: String?
    public let clientCertificate: String?
    public let clientKey: String?
    public let token: String?
    public let username: String?
    public let password: String?

    enum CodingKeys: String, CodingKey {
        case clientCertificateData = "client-certificate-data"
        case clientKeyData = "client-key-data"
        case clientCertificate = "client-certificate"
        case clientKey = "client-key"
        case token, username, password
    }
}

public struct NamedContext: Codable, Sendable {
    public let name: String
    public let context: Context
}

public struct Context: Codable, Sendable {
    public let cluster: String
    public let user: String
    public let namespace: String?
}

public struct ResolvedContext: Sendable {
    public let name: String
    public let cluster: Cluster
    public let user: User
    public let namespace: String?
}
