import Foundation

// MARK: - Public types

public struct PromSample: Sendable, Hashable {
    public let labels: [String: String]
    public let value: Double
    public let timestamp: Date
}

public struct PromSeries: Sendable {
    public let labels: [String: String]
    public let points: [(timestamp: Date, value: Double)]
}

/// Routes PromQL queries through the apiserver's service proxy. Inherits the
/// KubeClient's mTLS auth, so no extra credentials needed for Lens-style
/// in-cluster Prometheus installs.
public struct PrometheusClient: Sendable {
    public let namespace: String
    public let service: String
    public let port: Int
    public let scheme: String
    private let kube: KubeClient

    public init(kube: KubeClient, namespace: String, service: String, port: Int, scheme: String = "http") {
        self.kube = kube
        self.namespace = namespace
        self.service = service
        self.port = port
        self.scheme = scheme
    }

    private var basePath: String {
        // Apiserver service proxy. Scheme prefix tells the proxy whether to
        // talk HTTP or HTTPS to the upstream service.
        let svcRef = (scheme == "https") ? "https:\(service):\(port)" : "\(service):\(port)"
        return "/api/v1/namespaces/\(namespace)/services/\(svcRef)/proxy"
    }

    /// Instant PromQL query.
    public func query(_ promql: String, at time: Date? = nil) async throws -> [PromSample] {
        var path = basePath + "/api/v1/query?query=" + escape(promql)
        if let t = time {
            path += "&time=\(t.timeIntervalSince1970)"
        }
        let data = try await kube.getRaw(path)
        return try decodeInstant(data)
    }

    /// Range PromQL query over the given window.
    public func queryRange(
        _ promql: String,
        start: Date, end: Date,
        step: TimeInterval
    ) async throws -> [PromSeries] {
        let path = basePath
            + "/api/v1/query_range?query=" + escape(promql)
            + "&start=\(start.timeIntervalSince1970)"
            + "&end=\(end.timeIntervalSince1970)"
            + "&step=\(Int(step))"
        let data = try await kube.getRaw(path)
        return try decodeRange(data)
    }

    /// Healthy/ready probe — used by discovery.
    public func ready() async -> Bool {
        let path = basePath + "/-/ready"
        do {
            _ = try await kube.getRaw(path)
            return true
        } catch {
            return false
        }
    }

    private func escape(_ s: String) -> String {
        s.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? s
    }
}

// MARK: - Discovery

extension KubeClient {

    /// Discover a Prometheus service the cluster can talk to. Returns the
    /// first matching candidate that responds `ready`. Picks up the standard
    /// Lens (`lens-metrics/prometheus`), kube-prometheus-stack, and helm chart
    /// layouts.
    public func discoverPrometheus() async -> PrometheusClient? {
        let candidates: [(ns: String, svc: String, port: Int)] = [
            ("lens-metrics",            "prometheus",        80),
            ("monitoring",              "prometheus-k8s",    9090),
            ("monitoring",              "prometheus-operated", 9090),
            ("monitoring",              "prometheus-server", 80),
            ("monitoring",              "prometheus",        9090),
            ("prometheus",              "prometheus-server", 80),
            ("kube-prometheus-stack",   "prometheus-server", 80),
            ("observability",           "prometheus",        9090),
        ]
        for c in candidates {
            let client = PrometheusClient(kube: self, namespace: c.ns, service: c.svc, port: c.port)
            if await client.ready() { return client }
        }
        return nil
    }
}

// MARK: - Wire decoding

private struct PromInstantResponse: Decodable {
    let status: String
    let data: Data
    struct Data: Decodable {
        let resultType: String
        let result: [VectorEntry]
    }
    struct VectorEntry: Decodable {
        let metric: [String: String]
        /// Wire format: `[timestamp_seconds, "value_as_string"]`.
        let value: PromValue
    }
}

private struct PromRangeResponse: Decodable {
    let status: String
    let data: Data
    struct Data: Decodable {
        let resultType: String
        let result: [MatrixEntry]
    }
    struct MatrixEntry: Decodable {
        let metric: [String: String]
        /// Wire format: `[[timestamp_seconds, "value_as_string"], …]`.
        let values: [PromValue]
    }
}

/// PromQL responses encode samples as `[timestamp_seconds, "value_as_string"]`.
/// SwiftDecoder needs a custom Decodable here.
private struct PromValue: Decodable {
    let timestamp: Double
    let value: Double

    init(from decoder: Decoder) throws {
        var c = try decoder.unkeyedContainer()
        let ts: Double = try c.decode(Double.self)
        let valStr = try c.decode(String.self)
        self.timestamp = ts
        // Special string values: "NaN", "+Inf", "-Inf".
        switch valStr {
        case "NaN":  self.value = .nan
        case "+Inf": self.value = .infinity
        case "-Inf": self.value = -.infinity
        default:
            self.value = Double(valStr) ?? .nan
        }
    }
}

private func decodeInstant(_ data: Data) throws -> [PromSample] {
    let resp = try JSONDecoder().decode(PromInstantResponse.self, from: data)
    guard resp.status == "success" else {
        throw KubeError.decodeError("prometheus status=\(resp.status)")
    }
    return resp.data.result.map { entry in
        PromSample(
            labels: entry.metric,
            value: entry.value.value,
            timestamp: Date(timeIntervalSince1970: entry.value.timestamp))
    }
}

private func decodeRange(_ data: Data) throws -> [PromSeries] {
    let resp = try JSONDecoder().decode(PromRangeResponse.self, from: data)
    guard resp.status == "success" else {
        throw KubeError.decodeError("prometheus status=\(resp.status)")
    }
    return resp.data.result.map { entry in
        let points: [(Date, Double)] = entry.values.map {
            (Date(timeIntervalSince1970: $0.timestamp), $0.value)
        }
        return PromSeries(labels: entry.metric, points: points)
    }
}
