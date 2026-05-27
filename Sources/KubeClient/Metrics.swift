import Foundation

// MARK: - metrics.k8s.io types

/// One node's current resource usage as reported by metrics-server.
public struct NodeMetric: Sendable, Hashable {
    public let name: String
    /// CPU usage in nano-cores. Divide by 1e9 to get cores.
    public let cpuNanocores: Int64
    /// Working-set memory in bytes.
    public let memoryBytes: Int64
    /// When the sample was taken.
    public let timestamp: Date
    /// Width of the measurement window (seconds).
    public let window: TimeInterval

    public var cpuCores: Double { Double(cpuNanocores) / 1_000_000_000 }
}

/// One pod's container-level resource usage from metrics-server.
public struct PodMetric: Sendable, Hashable {
    public struct Container: Sendable, Hashable {
        public let name: String
        public let cpuNanocores: Int64
        public let memoryBytes: Int64
    }
    public let namespace: String
    public let name: String
    public let containers: [Container]
    public let timestamp: Date
    public let window: TimeInterval

    public var totalCpuNanocores: Int64 { containers.map(\.cpuNanocores).reduce(0, +) }
    public var totalMemoryBytes: Int64 { containers.map(\.memoryBytes).reduce(0, +) }
    public var totalCpuCores: Double { Double(totalCpuNanocores) / 1_000_000_000 }
}

extension KubeClient {

    /// All node metrics. Empty array if metrics-server is missing.
    public func nodeMetrics() async throws -> [NodeMetric] {
        let data = try await getRaw("/apis/metrics.k8s.io/v1beta1/nodes")
        let list = try JSONDecoder().decode(NodeMetricsList.self, from: data)
        return list.items.compactMap(NodeMetric.from)
    }

    /// All pod metrics in a namespace (nil = all namespaces).
    public func podMetrics(namespace: String? = nil) async throws -> [PodMetric] {
        let path: String
        if let ns = namespace, !ns.isEmpty {
            path = "/apis/metrics.k8s.io/v1beta1/namespaces/\(ns)/pods"
        } else {
            path = "/apis/metrics.k8s.io/v1beta1/pods"
        }
        let data = try await getRaw(path)
        let list = try JSONDecoder().decode(PodMetricsList.self, from: data)
        return list.items.compactMap(PodMetric.from)
    }
}

// MARK: - wire types

private struct NodeMetricsList: Decodable {
    let items: [Item]
    struct Item: Decodable {
        let metadata: Metadata
        let timestamp: String
        let window: String
        let usage: [String: String]
    }
    struct Metadata: Decodable { let name: String }
}

private struct PodMetricsList: Decodable {
    let items: [Item]
    struct Item: Decodable {
        let metadata: Metadata
        let timestamp: String
        let window: String
        let containers: [Container]
    }
    struct Metadata: Decodable {
        let name: String
        let namespace: String
    }
    struct Container: Decodable {
        let name: String
        let usage: [String: String]
    }
}

extension NodeMetric {
    fileprivate static func from(_ item: NodeMetricsList.Item) -> NodeMetric? {
        guard let cpu = parseCPU(item.usage["cpu"]),
              let mem = parseMemory(item.usage["memory"]) else { return nil }
        return NodeMetric(
            name: item.metadata.name,
            cpuNanocores: cpu,
            memoryBytes: mem,
            timestamp: parseRFC3339(item.timestamp) ?? Date(),
            window: parseDuration(item.window) ?? 30)
    }
}

extension PodMetric {
    fileprivate static func from(_ item: PodMetricsList.Item) -> PodMetric? {
        var cs: [PodMetric.Container] = []
        for c in item.containers {
            guard let cpu = parseCPU(c.usage["cpu"]),
                  let mem = parseMemory(c.usage["memory"]) else { continue }
            cs.append(PodMetric.Container(name: c.name, cpuNanocores: cpu, memoryBytes: mem))
        }
        return PodMetric(
            namespace: item.metadata.namespace,
            name: item.metadata.name,
            containers: cs,
            timestamp: parseRFC3339(item.timestamp) ?? Date(),
            window: parseDuration(item.window) ?? 30)
    }
}

// MARK: - Kubernetes quantity parsers

/// Parse Kubernetes CPU quantity → nanocores.
/// Examples: "100m" = 100 millicores = 100_000_000 nanocores. "2" = 2 cores.
/// "1930473432n" = 1.93 cores. "500u" = 500 microcores.
public func parseCPU(_ s: String?) -> Int64? {
    guard let s, !s.isEmpty else { return nil }
    let last = s.last!
    if last.isNumber || last == "." {
        // Plain cores, possibly fractional.
        guard let d = Double(s) else { return nil }
        return Int64(d * 1_000_000_000)
    }
    let suffix = String(last)
    let numPart = String(s.dropLast())
    guard let value = Double(numPart) else { return nil }
    switch suffix {
    case "n": return Int64(value)              // nanocores
    case "u": return Int64(value * 1_000)      // microcores
    case "m": return Int64(value * 1_000_000)  // millicores
    case "k": return Int64(value * 1_000_000_000 * 1_000)
    default:  return nil
    }
}

/// Parse Kubernetes memory quantity → bytes. Handles Ki/Mi/Gi/Ti/Pi/Ei and
/// the SI suffixes K/M/G/T/P/E.
public func parseMemory(_ s: String?) -> Int64? {
    guard let s, !s.isEmpty else { return nil }
    // Strip optional "i" for binary suffixes.
    let suffix2 = s.suffix(2)
    let suffix1 = s.suffix(1)

    if suffix2.count == 2, suffix2.last == "i" {
        let prefix = String(suffix2.first!)
        let num = String(s.dropLast(2))
        guard let d = Double(num) else { return nil }
        switch prefix {
        case "K": return Int64(d * 1024)
        case "M": return Int64(d * 1024 * 1024)
        case "G": return Int64(d * 1024 * 1024 * 1024)
        case "T": return Int64(d * 1024 * 1024 * 1024 * 1024)
        case "P": return Int64(d * 1024 * 1024 * 1024 * 1024 * 1024)
        case "E": return Int64(d * 1024 * 1024 * 1024 * 1024 * 1024 * 1024)
        default: break
        }
    }

    if let last = suffix1.first, last.isLetter {
        let num = String(s.dropLast())
        guard let d = Double(num) else { return nil }
        switch last {
        case "K": return Int64(d * 1_000)
        case "M": return Int64(d * 1_000_000)
        case "G": return Int64(d * 1_000_000_000)
        case "T": return Int64(d * 1_000_000_000_000)
        default: break
        }
    }

    return Int64(s)
}

private let rfc3339: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
    return f
}()
private let rfc3339NoFrac: ISO8601DateFormatter = {
    let f = ISO8601DateFormatter()
    f.formatOptions = [.withInternetDateTime]
    return f
}()

private func parseRFC3339(_ s: String) -> Date? {
    rfc3339.date(from: s) ?? rfc3339NoFrac.date(from: s)
}

private func parseDuration(_ s: String) -> TimeInterval? {
    // Kubernetes "go duration" — usually "30s" or "10.05s".
    if s.hasSuffix("s") {
        return Double(s.dropLast())
    }
    if s.hasSuffix("ms") {
        return Double(s.dropLast(2)).map { $0 / 1000 }
    }
    if s.hasSuffix("m") {
        return Double(s.dropLast()).map { $0 * 60 }
    }
    return Double(s)
}
