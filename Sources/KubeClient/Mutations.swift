import Foundation
import AsyncHTTPClient
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import Yams

extension KubeClient {
    /// Delete a resource by name. Returns the server's response payload (usually a Status).
    @discardableResult
    public func delete(
        group: String,
        version: String,
        plural: String,
        namespace: String?,
        name: String
    ) async throws -> Data {
        var path = resourcePath(group: group, version: version, plural: plural, namespace: namespace)
        path += "/\(name)"

        var request = HTTPClientRequest(url: "\(serverURL)\(path)")
        request.method = .DELETE
        applyAuth(&request.headers)

        let response = try await httpClient.execute(request, timeout: .seconds(30))
        let body = try await response.body.collect(upTo: 10 * 1024 * 1024)
        let code = response.status.code
        guard code == 200 || code == 202 else {
            throw KubeError.httpError(status: Int(code), body: String(buffer: body))
        }
        return Data(buffer: body)
    }

    /// Replace a resource with a new spec (PUT). The body must include
    /// `metadata.resourceVersion` of the currently-known version for the
    /// apiserver's optimistic-concurrency check.
    @discardableResult
    public func update(
        group: String,
        version: String,
        plural: String,
        namespace: String?,
        name: String,
        bodyJSON: Data
    ) async throws -> KubernetesObject {
        var path = resourcePath(group: group, version: version, plural: plural, namespace: namespace)
        path += "/\(name)"

        var request = HTTPClientRequest(url: "\(serverURL)\(path)")
        request.method = .PUT
        applyAuth(&request.headers)
        request.headers.add(name: "Content-Type", value: "application/json")
        request.body = .bytes(ByteBuffer(bytes: bodyJSON))

        let response = try await httpClient.execute(request, timeout: .seconds(30))
        let body = try await response.body.collect(upTo: 10 * 1024 * 1024)
        let code = response.status.code
        guard code == 200 || code == 201 else {
            throw KubeError.httpError(status: Int(code), body: String(buffer: body))
        }
        return try JSONDecoder().decode(KubernetesObject.self, from: Data(buffer: body))
    }

    /// Convenience for the YAML editor: parse YAML, send as JSON.
    @discardableResult
    public func applyYAML(
        group: String,
        version: String,
        plural: String,
        namespace: String?,
        name: String,
        yaml: String
    ) async throws -> KubernetesObject {
        guard let parsed = try Yams.load(yaml: yaml) else {
            throw KubeError.decodeError("YAML parsed to nil")
        }
        let json = try JSONSerialization.data(withJSONObject: parsed, options: [])
        return try await update(
            group: group, version: version, plural: plural,
            namespace: namespace, name: name, bodyJSON: json)
    }

    /// Get a single object by name (used by the YAML detail view).
    public func getObject(
        group: String,
        version: String,
        plural: String,
        namespace: String?,
        name: String
    ) async throws -> KubernetesObject {
        var path = resourcePath(group: group, version: version, plural: plural, namespace: namespace)
        path += "/\(name)"
        let data = try await getRaw(path)
        return try JSONDecoder().decode(KubernetesObject.self, from: data)
    }
}
