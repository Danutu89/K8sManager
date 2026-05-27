import Foundation
import AsyncHTTPClient
import NIOCore
import NIOFoundationCompat

extension KubeClient {
    /// Watch any resource — built-in or CRD — and yield events as they happen.
    ///
    /// The apiserver delivers newline-delimited JSON objects of the form
    /// `{"type":"ADDED|MODIFIED|DELETED|BOOKMARK|ERROR","object":{...}}`.
    /// We split on `\n` and decode each line independently.
    ///
    /// This is a *single* watch — when the server closes it (~5–10 min)
    /// the stream finishes. Use ``watchWithReconnect`` for a stream that
    /// recovers automatically.
    public func watch(
        group: String,
        version: String,
        plural: String,
        namespace: String? = nil,
        resourceVersion: String? = nil,
        allowBookmarks: Bool = true
    ) -> AsyncThrowingStream<WatchEvent, Error> {
        var path = resourcePath(group: group, version: version, plural: plural, namespace: namespace)
        var query = ["watch=true"]
        if allowBookmarks { query.append("allowWatchBookmarks=true") }
        if let rv = resourceVersion { query.append("resourceVersion=\(rv)") }
        path += "?" + query.joined(separator: "&")

        return AsyncThrowingStream { continuation in
            let task = Task {
                do {
                    let response = try await streamingGet(path)
                    var pending = Data()

                    for try await chunk in response.body {
                        pending.append(contentsOf: chunk.readableBytesView)

                        // Drain whole lines.
                        while let nl = pending.firstIndex(of: 0x0A) {
                            let lineRange = pending.startIndex..<nl
                            let line = pending.subdata(in: lineRange)
                            pending.removeSubrange(pending.startIndex...nl)
                            guard !line.isEmpty else { continue }

                            do {
                                let event = try JSONDecoder().decode(WatchEvent.self, from: line)
                                continuation.yield(event)
                            } catch {
                                // Don't kill the whole watch on one bad frame — log and continue.
                                // (In a real app, wire this to your logger.)
                                continue
                            }
                        }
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

    /// Same as ``watch`` but transparently reconnects forever, tracking the
    /// last seen resourceVersion across reconnects. This is what you almost
    /// always want for a UI.
    ///
    /// The stream only ends when the consumer stops iterating (or cancels
    /// the surrounding Task). Transient errors are swallowed with a short backoff.
    public func watchWithReconnect(
        group: String,
        version: String,
        plural: String,
        namespace: String? = nil,
        startingResourceVersion: String? = nil
    ) -> AsyncThrowingStream<WatchEvent, Error> {
        AsyncThrowingStream { continuation in
            let task = Task {
                var rv = startingResourceVersion
                var backoff: UInt64 = 250_000_000  // 250ms

                while !Task.isCancelled {
                    let stream = self.watch(
                        group: group, version: version, plural: plural,
                        namespace: namespace, resourceVersion: rv)
                    do {
                        for try await event in stream {
                            // BOOKMARK frames carry a fresh resourceVersion and nothing else;
                            // they're how we cheaply keep our cursor current.
                            if let newRV = event.object.resourceVersion {
                                rv = newRV
                            }
                            continuation.yield(event)
                            backoff = 250_000_000  // reset on success
                        }
                        // Server-side close — reconnect immediately.
                    } catch is CancellationError {
                        break
                    } catch {
                        // Transient. Back off, then retry. If rv is too old, the
                        // server will 410 — we drop it and start over.
                        if case KubeError.httpError(let status, _) = error, status == 410 {
                            rv = nil
                        }
                        try? await Task.sleep(nanoseconds: backoff)
                        backoff = min(backoff * 2, 10_000_000_000)  // cap at 10s
                    }
                }
                continuation.finish()
            }
            continuation.onTermination = { _ in task.cancel() }
        }
    }
}
