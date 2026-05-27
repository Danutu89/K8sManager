import Foundation
import AsyncHTTPClient
import NIOCore
import NIOFoundationCompat
import NIOHTTP1
import NIOPosix
import NIOSSL

/// A Kubernetes API client. Holds a persistent HTTP/2-capable client with
/// mTLS configured from a kubeconfig context.
///
/// Lifecycle: create one per cluster you talk to; call `shutdown()` before
/// dropping it. The underlying `HTTPClient` uses the singleton event-loop
/// group so it's cheap to have several.
public final class KubeClient: @unchecked Sendable {
    public let serverURL: String
    public let defaultNamespace: String?
    public let contextName: String

    internal let httpClient: HTTPClient
    private let bearerToken: String?
    private let basicAuth: String?
    /// Exposed so the WebSocket exec path can reuse the same trust + mTLS posture.
    internal let currentTLSConfiguration: NIOSSL.TLSConfiguration

    /// Convenience: load `~/.kube/config` (or `$KUBECONFIG`) and connect using
    /// the current context.
    public static func fromDefaultKubeconfig(contextName: String? = nil) throws -> KubeClient {
        let config = try Kubeconfig.loadDefault()
        return try KubeClient(kubeconfig: config, contextName: contextName)
    }

    public static func fromKubeconfig(path: String, contextName: String? = nil) throws -> KubeClient {
        let config = try Kubeconfig.load(path: path)
        return try KubeClient(kubeconfig: config, contextName: contextName)
    }

    public convenience init(kubeconfig: Kubeconfig, contextName: String? = nil) throws {
        let resolved = try kubeconfig.resolve(contextName: contextName)
        try self.init(resolved: resolved)
    }

    public init(resolved: ResolvedContext) throws {
        self.contextName = resolved.name
        self.defaultNamespace = resolved.namespace

        let server = resolved.cluster.server.trimmingCharacters(in: .whitespacesAndNewlines)
        guard URL(string: server) != nil else {
            throw KubeError.invalidServerURL(server)
        }
        self.serverURL = server.hasSuffix("/") ? String(server.dropLast()) : server

        // --- Build TLS configuration -------------------------------------
        var tls = TLSConfiguration.makeClientConfiguration()

        if resolved.cluster.insecureSkipTlsVerify == true {
            tls.certificateVerification = .none
        } else if let caB64 = resolved.cluster.certificateAuthorityData,
                  let caData = Data(base64Encoded: stripPEMWhitespace(caB64)) {
            let certs = try NIOSSLCertificate.fromPEMBytes(Array(caData))
            tls.trustRoots = .certificates(certs)
        } else if let caPath = resolved.cluster.certificateAuthority {
            tls.trustRoots = .file(caPath)
        }
        // else: fall back to system trust roots.

        // Client cert auth (k3s default).
        if let certB64 = resolved.user.clientCertificateData,
           let keyB64 = resolved.user.clientKeyData,
           let certData = Data(base64Encoded: stripPEMWhitespace(certB64)),
           let keyData = Data(base64Encoded: stripPEMWhitespace(keyB64)) {
            let certs = try NIOSSLCertificate.fromPEMBytes(Array(certData))
            tls.certificateChain = certs.map { .certificate($0) }
            tls.privateKey = .privateKey(try NIOSSLPrivateKey(bytes: Array(keyData), format: .pem))
        } else if let certPath = resolved.user.clientCertificate,
                  let keyPath = resolved.user.clientKey {
            let certs = try NIOSSLCertificate.fromPEMFile(certPath)
            tls.certificateChain = certs.map { .certificate($0) }
            let keyBytes = try [UInt8](Data(contentsOf: URL(fileURLWithPath: keyPath)))
            tls.privateKey = .privateKey(try NIOSSLPrivateKey(bytes: keyBytes, format: .pem))
        }

        // --- Other auth modes --------------------------------------------
        self.bearerToken = resolved.user.token
        if let u = resolved.user.username, let p = resolved.user.password {
            let raw = "\(u):\(p)".data(using: .utf8) ?? Data()
            self.basicAuth = raw.base64EncodedString()
        } else {
            self.basicAuth = nil
        }

        // Stash the TLS config so the WebSocket exec path can reuse it.
        self.currentTLSConfiguration = tls

        // --- HTTP client -------------------------------------------------
        var config = HTTPClient.Configuration(tlsConfiguration: tls)
        config.timeout = HTTPClient.Configuration.Timeout(
            connect: .seconds(30),
            read: nil  // no read timeout — watches stay open for a long time
        )
        // Keep idle connections around so list-then-watch is one TCP setup.
        config.connectionPool = HTTPClient.Configuration.ConnectionPool(
            idleTimeout: .seconds(60)
        )
        // Force MultiThreadedEventLoopGroup (BSD sockets + NIOSSL). The
        // platform-default `.singleton` provider on macOS uses
        // NIOTransportServices (Network.framework), which crashes on
        // TLSConfiguration.certificateChain — i.e. mTLS, which is exactly
        // what k3s uses by default.
        self.httpClient = HTTPClient(
            eventLoopGroupProvider: .shared(MultiThreadedEventLoopGroup.singleton),
            configuration: config
        )
    }

    public func shutdown() async throws {
        try await httpClient.shutdown()
    }

    // MARK: - Low-level HTTP

    /// Apply authorization headers for the exec/WebSocket path — no Accept header.
    internal func applyAuthForExec(_ headers: inout HTTPHeaders) {
        if let token = bearerToken {
            headers.add(name: "Authorization", value: "Bearer \(token)")
        } else if let basic = basicAuth {
            headers.add(name: "Authorization", value: "Basic \(basic)")
        }
    }

    /// Apply authorization headers. Internal so the watch path can share it.
    func applyAuth(_ headers: inout HTTPHeaders) {
        if let token = bearerToken {
            headers.add(name: "Authorization", value: "Bearer \(token)")
        } else if let basic = basicAuth {
            headers.add(name: "Authorization", value: "Basic \(basic)")
        }
        headers.add(name: "Accept", value: "application/json")
        headers.add(name: "User-Agent", value: "k8sm/0.1 (KubeClient)")
    }

    /// Issue a buffered GET. Use this for lists and singletons, not for watches.
    public func getRaw(_ path: String, timeout: TimeAmount = .seconds(60)) async throws -> Data {
        var request = HTTPClientRequest(url: "\(serverURL)\(path)")
        request.method = .GET
        applyAuth(&request.headers)

        let response = try await httpClient.execute(request, timeout: timeout)
        let bodyBuf = try await response.body.collect(upTo: 100 * 1024 * 1024)
        if response.status != .ok {
            let msg = String(buffer: bodyBuf)
            throw KubeError.httpError(status: Int(response.status.code), body: msg)
        }
        return Data(buffer: bodyBuf)
    }

    /// Streaming GET — for the watch endpoint. Returns the live response so
    /// callers can iterate `response.body` themselves.
    func streamingGet(_ path: String) async throws -> HTTPClientResponse {
        var request = HTTPClientRequest(url: "\(serverURL)\(path)")
        request.method = .GET
        applyAuth(&request.headers)
        // Long deadline; the apiserver will close the stream itself periodically.
        let response = try await httpClient.execute(request, timeout: .hours(24))
        guard response.status == .ok else {
            let body = try await response.body.collect(upTo: 1024 * 1024)
            throw KubeError.httpError(
                status: Int(response.status.code),
                body: String(buffer: body))
        }
        return response
    }

    // MARK: - Generic typed list

    /// List instances of any resource — built-in or CRD.
    /// `group` is "" for core/v1 (pods, services, etc).
    public func list(
        group: String,
        version: String,
        plural: String,
        namespace: String? = nil
    ) async throws -> KubernetesList {
        let path = resourcePath(group: group, version: version, plural: plural, namespace: namespace)
        let data = try await getRaw(path)
        do {
            return try JSONDecoder().decode(KubernetesList.self, from: data)
        } catch {
            throw KubeError.decodeError("\(error)")
        }
    }
}

// MARK: - Helpers

/// kubeconfig base64 fields are sometimes wrapped to ~80 cols. `Data(base64Encoded:)`
/// is strict about whitespace, so strip it.
private func stripPEMWhitespace(_ s: String) -> String {
    s.filter { !$0.isWhitespace }
}

/// Build the canonical Kubernetes REST path for a resource.
func resourcePath(group: String, version: String, plural: String, namespace: String?) -> String {
    var p = group.isEmpty ? "/api/\(version)" : "/apis/\(group)/\(version)"
    if let ns = namespace, !ns.isEmpty {
        p += "/namespaces/\(ns)"
    }
    p += "/\(plural)"
    return p
}
