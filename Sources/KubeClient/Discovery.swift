import Foundation

extension KubeClient {
    /// List every CustomResourceDefinition in the cluster.
    ///
    /// Each returned object has `spec.group`, `spec.names.plural`,
    /// `spec.versions[].name`, `spec.scope` — use those to drive `list`/`watch`
    /// of the underlying CR instances.
    public func listCRDs() async throws -> [KubernetesObject] {
        let data = try await getRaw("/apis/apiextensions.k8s.io/v1/customresourcedefinitions")
        let list = try JSONDecoder().decode(KubernetesList.self, from: data)
        return list.items
    }

    /// Convenience: list all instances of a given CRD by its CRD object.
    /// Picks the storage version (the one with `storage: true`).
    public func listCustomResources(of crd: KubernetesObject, namespace: String? = nil) async throws -> KubernetesList {
        guard let group = crd.raw["spec"]?["group"]?.stringValue,
              let plural = crd.raw["spec"]?["names"]?["plural"]?.stringValue else {
            throw KubeError.decodeError("CRD is missing spec.group or spec.names.plural")
        }
        let version = storageVersion(of: crd) ?? "v1"
        return try await list(group: group, version: version, plural: plural, namespace: namespace)
    }

    /// Pick the storage version of a CRD (falling back to the first served version).
    public func storageVersion(of crd: KubernetesObject) -> String? {
        guard let versions = crd.raw["spec"]?["versions"]?.arrayValue else { return nil }
        if let storage = versions.first(where: { $0["storage"]?.boolValue == true })?["name"]?.stringValue {
            return storage
        }
        return versions.first(where: { $0["served"]?.boolValue == true })?["name"]?.stringValue
            ?? versions.first?["name"]?.stringValue
    }

    // MARK: - API discovery (built-ins + CRDs in one list)

    /// Enumerate every resource the apiserver currently serves.
    /// This is what you'd populate a sidebar with.
    public func discoverAllResources() async throws -> [APIResource] {
        var out: [APIResource] = []

        // Core /v1 group (pods, services, configmaps, ...)
        if let data = try? await getRaw("/api/v1"),
           let parsed = try? JSONDecoder().decode(APIResourceListWire.self, from: data) {
            out.append(contentsOf: parsed.resources.compactMap { wire in
                // Skip subresources like "pods/log", "pods/exec" for the listing.
                guard !wire.name.contains("/") else { return nil }
                return APIResource(
                    group: "", version: "v1",
                    name: wire.name, kind: wire.kind,
                    namespaced: wire.namespaced,
                    verbs: wire.verbs)
            })
        }

        // All /apis groups.
        let groupsData = try await getRaw("/apis")
        let groupList = try JSONDecoder().decode(APIGroupListWire.self, from: groupsData)

        // Fetch each group's preferred version concurrently — many clusters
        // have 30+ groups, serially this would be slow.
        await withTaskGroup(of: [APIResource].self) { group in
            for g in groupList.groups {
                let preferred = g.preferredVersion?.version
                    ?? g.versions.first?.version
                guard let version = preferred else { continue }
                group.addTask { [self] in
                    let path = "/apis/\(g.name)/\(version)"
                    guard let data = try? await self.getRaw(path),
                          let parsed = try? JSONDecoder().decode(APIResourceListWire.self, from: data)
                    else { return [] }
                    return parsed.resources.compactMap { wire in
                        guard !wire.name.contains("/") else { return nil }
                        return APIResource(
                            group: g.name, version: version,
                            name: wire.name, kind: wire.kind,
                            namespaced: wire.namespaced,
                            verbs: wire.verbs)
                    }
                }
            }
            for await chunk in group {
                out.append(contentsOf: chunk)
            }
        }

        return out.sorted { $0.groupVersion + "/" + $0.name < $1.groupVersion + "/" + $1.name }
    }
}

// MARK: - Wire types for discovery endpoints

private struct APIResourceListWire: Decodable {
    let resources: [Item]
    struct Item: Decodable {
        let name: String
        let kind: String
        let namespaced: Bool
        let verbs: [String]
    }
}

private struct APIGroupListWire: Decodable {
    let groups: [Group]
    struct Group: Decodable {
        let name: String
        let preferredVersion: Version?
        let versions: [Version]
        struct Version: Decodable {
            let groupVersion: String
            let version: String
        }
    }
}
