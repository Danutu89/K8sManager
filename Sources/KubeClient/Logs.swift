import Foundation
import AsyncHTTPClient
import NIOCore
import NIOFoundationCompat

extension KubeClient {
    /// Stream a pod's logs, following new lines as they arrive (`follow=true`).
    ///
    /// Yields raw bytes as the kernel/container produces them — we don't try to
    /// split on newlines because partial lines mid-stream are common and the
    /// consumer (a log view) usually wants to render as-it-arrives.
    public func streamPodLogs(
        namespace: String,
        pod: String,
        container: String? = nil,
        follow: Bool = true,
        previous: Bool = false,
        tailLines: Int? = 500,
        sinceSeconds: Int? = nil,
        sinceTime: String? = nil,
        timestamps: Bool = true
    ) -> AsyncThrowingStream<Data, Error> {
        var query: [String] = []
        if follow { query.append("follow=true") }
        if previous { query.append("previous=true") }
        if let c = container { query.append("container=\(c)") }
        if let t = tailLines { query.append("tailLines=\(t)") }
        if let s = sinceSeconds { query.append("sinceSeconds=\(s)") }
        if let t = sinceTime,
           let escaped = t.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) {
            query.append("sinceTime=\(escaped)")
        }
        if timestamps { query.append("timestamps=true") }

        let path = "/api/v1/namespaces/\(namespace)/pods/\(pod)/log?" + query.joined(separator: "&")

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let response = try await streamingGet(path)
                    for try await chunk in response.body {
                        continuation.yield(Data(chunk.readableBytesView))
                    }
                    continuation.finish()
                } catch is CancellationError {
                    continuation.finish()
                } catch {
                    continuation.finish(throwing: error)
                }
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }

    /// Get the containers of a pod, so the UI can offer a picker.
    public func podContainers(namespace: String, pod: String) async throws -> [String] {
        let data = try await getRaw("/api/v1/namespaces/\(namespace)/pods/\(pod)")
        let obj = try JSONDecoder().decode(KubernetesObject.self, from: data)
        let containers = obj.raw["spec"]?["containers"]?.arrayValue ?? []
        return containers.compactMap { $0["name"]?.stringValue }
    }
}
