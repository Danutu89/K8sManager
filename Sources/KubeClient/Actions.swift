import Foundation
import AsyncHTTPClient
import NIOCore
import NIOFoundationCompat
import NIOHTTP1

// MARK: - Patch types

public enum PatchType: String, Sendable {
    case strategicMerge = "application/strategic-merge-patch+json"
    case merge          = "application/merge-patch+json"
    case json           = "application/json-patch+json"
    case apply          = "application/apply-patch+yaml"
}

extension KubeClient {

    /// Generic PATCH against a resource (or one of its subresources).
    @discardableResult
    public func patch(
        group: String, version: String, plural: String,
        namespace: String?, name: String,
        type: PatchType, body: Data,
        subresource: String? = nil
    ) async throws -> KubernetesObject {
        var path = resourcePath(group: group, version: version, plural: plural, namespace: namespace)
        path += "/\(name)"
        if let sub = subresource, !sub.isEmpty { path += "/\(sub)" }

        var request = HTTPClientRequest(url: "\(serverURL)\(path)")
        request.method = .PATCH
        applyAuth(&request.headers)
        request.headers.add(name: "Content-Type", value: type.rawValue)
        request.body = .bytes(ByteBuffer(bytes: body))

        let response = try await httpClient.execute(request, timeout: .seconds(30))
        let bodyBuf = try await response.body.collect(upTo: 10 * 1024 * 1024)
        let code = response.status.code
        guard code == 200 || code == 201 else {
            throw KubeError.httpError(status: Int(code), body: String(buffer: bodyBuf))
        }
        return try JSONDecoder().decode(KubernetesObject.self, from: Data(buffer: bodyBuf))
    }

    /// Generic POST — used for eviction, cronjob trigger, etc.
    @discardableResult
    public func postJSON(
        path: String, body: Data,
        acceptCodes: [UInt] = [200, 201, 202]
    ) async throws -> Data {
        var request = HTTPClientRequest(url: "\(serverURL)\(path)")
        request.method = .POST
        applyAuth(&request.headers)
        request.headers.add(name: "Content-Type", value: "application/json")
        request.body = .bytes(ByteBuffer(bytes: body))

        let response = try await httpClient.execute(request, timeout: .seconds(30))
        let bodyBuf = try await response.body.collect(upTo: 10 * 1024 * 1024)
        guard acceptCodes.contains(response.status.code) else {
            throw KubeError.httpError(status: Int(response.status.code), body: String(buffer: bodyBuf))
        }
        return Data(buffer: bodyBuf)
    }
}

// MARK: - Workload controls (Deployment, StatefulSet, ReplicaSet, DaemonSet)

extension KubeClient {

    /// Scale a workload via the `/scale` subresource.
    @discardableResult
    public func scale(
        group: String, version: String, plural: String,
        namespace: String?, name: String, replicas: Int
    ) async throws -> KubernetesObject {
        let body: [String: Any] = ["spec": ["replicas": replicas]]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await patch(
            group: group, version: version, plural: plural,
            namespace: namespace, name: name,
            type: .strategicMerge, body: data, subresource: "scale")
    }

    /// Rolling restart by stamping a unique annotation onto the pod template.
    /// Works on Deployment / StatefulSet / DaemonSet.
    @discardableResult
    public func rolloutRestart(
        group: String, version: String, plural: String,
        namespace: String?, name: String
    ) async throws -> KubernetesObject {
        let now = ISO8601DateFormatter().string(from: Date())
        let body: [String: Any] = [
            "spec": [
                "template": [
                    "metadata": [
                        "annotations": [
                            "kubectl.kubernetes.io/restartedAt": now
                        ]
                    ]
                ]
            ]
        ]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await patch(
            group: group, version: version, plural: plural,
            namespace: namespace, name: name,
            type: .strategicMerge, body: data)
    }

    /// Pause or resume a Deployment rollout.
    @discardableResult
    public func setDeploymentPaused(
        namespace: String, name: String, paused: Bool
    ) async throws -> KubernetesObject {
        let body: [String: Any] = ["spec": ["paused": paused]]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await patch(
            group: "apps", version: "v1", plural: "deployments",
            namespace: namespace, name: name,
            type: .strategicMerge, body: data)
    }

    // MARK: Rollout history + rollback

    public struct DeploymentRevision: Sendable, Identifiable {
        public let revision: Int
        public let replicaSetName: String
        public let replicaSet: KubernetesObject
        public var id: Int { revision }
        public var changeCause: String? {
            replicaSet.raw["metadata"]?["annotations"]?["kubernetes.io/change-cause"]?.stringValue
        }
        public var createdAt: String? { replicaSet.creationTimestamp }
        public var primaryImage: String? {
            replicaSet.raw["spec"]?["template"]?["spec"]?["containers"]?[0]?["image"]?.stringValue
        }
        public var replicas: Int? {
            replicaSet.raw["spec"]?["replicas"]?.intValue.map(Int.init)
        }
    }

    /// List ReplicaSets owned by a Deployment, sorted by revision (newest first).
    public func deploymentRevisions(
        namespace: String, deployment: String
    ) async throws -> [DeploymentRevision] {
        let list = try await self.list(
            group: "apps", version: "v1", plural: "replicasets", namespace: namespace)
        let owned = list.items.filter { obj in
            guard let owners = obj.raw["metadata"]?["ownerReferences"]?.arrayValue else { return false }
            return owners.contains {
                $0["kind"]?.stringValue == "Deployment" &&
                $0["name"]?.stringValue == deployment
            }
        }
        let revisions: [DeploymentRevision] = owned.compactMap { rs in
            let revStr = rs.raw["metadata"]?["annotations"]?["deployment.kubernetes.io/revision"]?.stringValue
            let rev = Int(revStr ?? "") ?? 0
            return DeploymentRevision(
                revision: rev,
                replicaSetName: rs.name ?? "",
                replicaSet: rs)
        }
        return revisions.sorted { $0.revision > $1.revision }
    }

    /// Roll a Deployment back to a previous revision by replacing its
    /// spec.template with the ReplicaSet's template (less the pod-template-hash
    /// label, which the controller manages on its own).
    @discardableResult
    public func rollbackDeployment(
        namespace: String, name: String, toRevision rev: DeploymentRevision
    ) async throws -> KubernetesObject {
        let rsJSON = try JSONEncoder().encode(rev.replicaSet)
        guard let rsDict = try JSONSerialization.jsonObject(with: rsJSON) as? [String: Any],
              let rsSpec = rsDict["spec"] as? [String: Any],
              var template = rsSpec["template"] as? [String: Any] else {
            throw KubeError.decodeError("revision has no spec.template")
        }
        if var metadata = template["metadata"] as? [String: Any],
           var labels = metadata["labels"] as? [String: Any] {
            labels.removeValue(forKey: "pod-template-hash")
            metadata["labels"] = labels
            template["metadata"] = metadata
        }
        let patchBody: [String: Any] = ["spec": ["template": template]]
        let data = try JSONSerialization.data(withJSONObject: patchBody)
        return try await patch(
            group: "apps", version: "v1", plural: "deployments",
            namespace: namespace, name: name,
            type: .strategicMerge, body: data)
    }
}

// MARK: - Pod controls

extension KubeClient {

    /// Issue a graceful eviction request. Respects PodDisruptionBudgets.
    public func evictPod(
        namespace: String, name: String,
        gracePeriodSeconds: Int? = nil
    ) async throws {
        var deleteOptions: [String: Any] = [:]
        if let g = gracePeriodSeconds { deleteOptions["gracePeriodSeconds"] = g }
        var eviction: [String: Any] = [
            "apiVersion": "policy/v1",
            "kind": "Eviction",
            "metadata": ["name": name, "namespace": namespace]
        ]
        if !deleteOptions.isEmpty { eviction["deleteOptions"] = deleteOptions }

        let body = try JSONSerialization.data(withJSONObject: eviction)
        _ = try await postJSON(
            path: "/api/v1/namespaces/\(namespace)/pods/\(name)/eviction",
            body: body)
    }
}

// MARK: - Node controls

extension KubeClient {

    /// Cordon (unschedulable=true) or uncordon (unschedulable=false) a node.
    @discardableResult
    public func setNodeCordon(name: String, unschedulable: Bool) async throws -> KubernetesObject {
        let body: [String: Any] = ["spec": ["unschedulable": unschedulable]]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await patch(
            group: "", version: "v1", plural: "nodes",
            namespace: nil, name: name,
            type: .strategicMerge, body: data)
    }

    /// List pods scheduled on a node. Used by the Drain action to evict them.
    public func podsOnNode(name: String) async throws -> [KubernetesObject] {
        // FieldSelector on the listing endpoint.
        var path = "/api/v1/pods?fieldSelector=spec.nodeName=\(name)"
        if let escaped = name.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            path = "/api/v1/pods?fieldSelector=spec.nodeName=\(escaped)"
        }
        let data = try await getRaw(path)
        let list = try JSONDecoder().decode(KubernetesList.self, from: data)
        return list.items
    }

    /// Drain a node: cordon then evict every non-DaemonSet pod. Yields progress
    /// events so the UI can show "evicting pod X (3 of 12)…".
    public enum DrainEvent: Sendable {
        case cordoned
        case skipping(pod: String, reason: String)
        case evicting(pod: String, index: Int, total: Int)
        case evicted(pod: String)
        case failed(pod: String, error: String)
        case finished
    }

    public func drainNode(
        name: String, force: Bool = false, ignoreDaemonSets: Bool = true
    ) -> AsyncThrowingStream<DrainEvent, Error> {
        AsyncThrowingStream { continuation in
            Task {
                do {
                    _ = try await setNodeCordon(name: name, unschedulable: true)
                    continuation.yield(.cordoned)

                    let pods = try await podsOnNode(name: name)
                    // Skip DaemonSet-owned pods; you can't evict them.
                    let evictable = pods.filter { p in
                        let owners = p.raw["metadata"]?["ownerReferences"]?.arrayValue ?? []
                        let isDS = owners.contains { $0["kind"]?.stringValue == "DaemonSet" }
                        if isDS {
                            continuation.yield(.skipping(pod: p.name ?? "?", reason: "DaemonSet-owned"))
                            return !ignoreDaemonSets
                        }
                        // Mirror pods can't be evicted either.
                        let isMirror = p.raw["metadata"]?["annotations"]?["kubernetes.io/config.mirror"] != nil
                        if isMirror {
                            continuation.yield(.skipping(pod: p.name ?? "?", reason: "mirror pod"))
                            return false
                        }
                        return true
                    }

                    for (idx, pod) in evictable.enumerated() {
                        guard let podName = pod.name, let ns = pod.namespace else { continue }
                        continuation.yield(.evicting(pod: podName, index: idx + 1, total: evictable.count))
                        do {
                            try await evictPod(namespace: ns, name: podName)
                            continuation.yield(.evicted(pod: podName))
                        } catch {
                            continuation.yield(.failed(pod: podName, error: "\(error)"))
                            if !force { continuation.finish(throwing: error); return }
                        }
                    }
                    continuation.yield(.finished)
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
        }
    }
}

// MARK: - CronJob controls

extension KubeClient {

    /// Suspend or resume a CronJob.
    @discardableResult
    public func setCronJobSuspended(
        namespace: String, name: String, suspended: Bool
    ) async throws -> KubernetesObject {
        let body: [String: Any] = ["spec": ["suspend": suspended]]
        let data = try JSONSerialization.data(withJSONObject: body)
        return try await patch(
            group: "batch", version: "v1", plural: "cronjobs",
            namespace: namespace, name: name,
            type: .strategicMerge, body: data)
    }

    /// Trigger a CronJob ad-hoc: creates a Job from its jobTemplate.
    /// Matches `kubectl create job --from=cronjob/<name>` behaviour.
    @discardableResult
    public func triggerCronJob(
        namespace: String, name: String
    ) async throws -> KubernetesObject {
        let cj = try await getObject(
            group: "batch", version: "v1", plural: "cronjobs",
            namespace: namespace, name: name)
        let cjJSON = try JSONEncoder().encode(cj)
        guard let cjDict = try JSONSerialization.jsonObject(with: cjJSON) as? [String: Any],
              let spec = cjDict["spec"] as? [String: Any],
              let template = spec["jobTemplate"] as? [String: Any] else {
            throw KubeError.decodeError("CronJob has no spec.jobTemplate")
        }
        let jobName = "\(name)-manual-\(Int(Date().timeIntervalSince1970))"
        var job: [String: Any] = [
            "apiVersion": "batch/v1",
            "kind": "Job",
            "metadata": [
                "name": jobName,
                "namespace": namespace,
                "annotations": ["cronjob.kubernetes.io/instantiate": "manual"]
            ]
        ]
        if let templateSpec = template["spec"] {
            job["spec"] = templateSpec
        }
        let body = try JSONSerialization.data(withJSONObject: job)
        let raw = try await postJSON(
            path: "/apis/batch/v1/namespaces/\(namespace)/jobs",
            body: body)
        return try JSONDecoder().decode(KubernetesObject.self, from: raw)
    }
}
