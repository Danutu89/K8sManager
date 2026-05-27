import Foundation
import ArgumentParser
import KubeClient

@main
struct K8sm: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "k8sm",
        abstract: "Lightweight Kubernetes manager — CLI demo for the KubeClient library.",
        subcommands: [Info.self, Contexts.self, CRDs.self, Resources.self, Watch.self],
        defaultSubcommand: Info.self
    )
}

// MARK: - Shared options

struct KubeOptions: ParsableArguments {
    @Option(name: .long, help: "Path to kubeconfig (defaults to $KUBECONFIG or ~/.kube/config).")
    var kubeconfig: String?

    @Option(name: .long, help: "Context to use (defaults to current-context).")
    var context: String?

    func makeClient() throws -> KubeClient {
        if let path = kubeconfig {
            return try KubeClient.fromKubeconfig(path: path, contextName: context)
        }
        return try KubeClient.fromDefaultKubeconfig(contextName: context)
    }
}

// Run `body` with a freshly-built client and always shut it down.
func withClient<T>(_ opts: KubeOptions, _ body: (KubeClient) async throws -> T) async throws -> T {
    let client = try opts.makeClient()
    do {
        let result = try await body(client)
        try await client.shutdown()
        return result
    } catch {
        try? await client.shutdown()
        throw error
    }
}

// MARK: - info

struct Info: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Show context info and server /version.")

    @OptionGroup var opts: KubeOptions

    func run() async throws {
        try await withClient(opts) { client in
            print("Context:   \(client.contextName)")
            print("Server:    \(client.serverURL)")
            print("Namespace: \(client.defaultNamespace ?? "(default)")")
            let data = try await client.getRaw("/version")
            print("---")
            print(String(data: data, encoding: .utf8) ?? "<binary>")
        }
    }
}

// MARK: - contexts

struct Contexts: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List contexts in kubeconfig.")

    @Option(name: .long) var kubeconfig: String?

    func run() async throws {
        let config: Kubeconfig
        if let path = kubeconfig {
            config = try Kubeconfig.load(path: path)
        } else {
            config = try Kubeconfig.loadDefault()
        }
        for ctx in config.contexts {
            let marker = ctx.name == config.currentContext ? "*" : " "
            print("\(marker) \(ctx.name)  (cluster: \(ctx.context.cluster), user: \(ctx.context.user))")
        }
    }
}

// MARK: - crds

struct CRDs: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "crds",
        abstract: "List all CustomResourceDefinitions in the cluster.")

    @OptionGroup var opts: KubeOptions

    @Flag(name: .long, help: "Print details (group, versions, scope) instead of just names.")
    var verbose = false

    func run() async throws {
        try await withClient(opts) { client in
            let crds = try await client.listCRDs()
            print("Found \(crds.count) CRDs")
            for crd in crds {
                guard let name = crd.name else { continue }
                if !verbose {
                    print(name)
                    continue
                }
                let group = crd.raw["spec"]?["group"]?.stringValue ?? "?"
                let kind = crd.raw["spec"]?["names"]?["kind"]?.stringValue ?? "?"
                let scope = crd.raw["spec"]?["scope"]?.stringValue ?? "?"
                let versions = (crd.raw["spec"]?["versions"]?.arrayValue ?? [])
                    .compactMap { $0["name"]?.stringValue }
                    .joined(separator: ",")
                print("\(name)")
                print("  group=\(group)  kind=\(kind)  scope=\(scope)  versions=\(versions)")
            }
        }
    }
}

// MARK: - resources

struct Resources: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "List every resource the apiserver serves (built-ins + CRDs).")

    @OptionGroup var opts: KubeOptions

    func run() async throws {
        try await withClient(opts) { client in
            let resources = try await client.discoverAllResources()
            print("Discovered \(resources.count) resources")
            for r in resources {
                let scope = r.namespaced ? "ns" : "cl"
                print("\(scope)  \(r.groupVersion)/\(r.name)  (\(r.kind))")
            }
        }
    }
}

// MARK: - watch

struct Watch: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        abstract: "Watch a resource. Examples: `k8sm watch pods`, `k8sm watch apps/v1/deployments`.")

    @OptionGroup var opts: KubeOptions

    @Argument(help: "Resource to watch. Either a bare plural ('pods') or 'group/version/plural'.")
    var resource: String

    @Option(name: .long, help: "Namespace (default: all namespaces).")
    var namespace: String?

    @Flag(name: .long, help: "Print the full object JSON on each event.")
    var full = false

    func run() async throws {
        let (group, version, plural) = try parseGVR(resource)
        try await withClient(opts) { client in
            print("Watching \(group.isEmpty ? "" : group + "/")\(version)/\(plural) — Ctrl-C to stop")
            let stream = client.watchWithReconnect(
                group: group, version: version, plural: plural, namespace: namespace)
            for try await event in stream {
                let kind = event.object.kind ?? "?"
                let ns = event.object.namespace ?? "-"
                let name = event.object.name ?? "?"
                if full {
                    let data = try JSONEncoder().encode(event.object)
                    print("[\(event.type.rawValue)] \(kind) \(ns)/\(name)")
                    print(String(data: data, encoding: .utf8) ?? "")
                } else {
                    print("[\(event.type.rawValue)] \(kind) \(ns)/\(name)")
                }
            }
        }
    }

    /// Accepts: "pods", "v1/pods", "apps/v1/deployments".
    private func parseGVR(_ s: String) throws -> (String, String, String) {
        let parts = s.split(separator: "/").map(String.init)
        switch parts.count {
        case 1:
            return ("", "v1", parts[0])
        case 2:
            return ("", parts[0], parts[1])
        case 3:
            return (parts[0], parts[1], parts[2])
        default:
            throw ValidationError("resource must be 'plural', 'version/plural', or 'group/version/plural'")
        }
    }
}
