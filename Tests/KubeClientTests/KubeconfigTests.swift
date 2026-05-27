import XCTest
@testable import KubeClient

final class KubeconfigTests: XCTestCase {

    /// A realistic k3s kubeconfig (cert+key auth, custom CA, single context).
    /// The base64 blobs are bogus — we only test parsing/resolution, not TLS.
    private let k3sYaml = """
    apiVersion: v1
    kind: Config
    clusters:
    - cluster:
        certificate-authority-data: TEFEQVRBQ0FEQVRB
        server: https://127.0.0.1:6443
      name: default
    contexts:
    - context:
        cluster: default
        user: default
      name: default
    current-context: default
    users:
    - name: default
      user:
        client-certificate-data: Q0VSVERBVEE=
        client-key-data: S0VZREFUQQ==
    """

    func testParseK3sKubeconfig() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("k3s-\(UUID()).yaml")
        try k3sYaml.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfg = try Kubeconfig.load(path: tmp.path)
        XCTAssertEqual(cfg.currentContext, "default")
        XCTAssertEqual(cfg.clusters.count, 1)
        XCTAssertEqual(cfg.clusters[0].cluster.server, "https://127.0.0.1:6443")
        XCTAssertEqual(cfg.clusters[0].cluster.certificateAuthorityData, "TEFEQVRBQ0FEQVRB")
        XCTAssertEqual(cfg.users[0].user.clientCertificateData, "Q0VSVERBVEE=")
        XCTAssertEqual(cfg.users[0].user.clientKeyData, "S0VZREFUQQ==")
    }

    func testResolveCurrentContext() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("k3s-\(UUID()).yaml")
        try k3sYaml.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfg = try Kubeconfig.load(path: tmp.path)
        let resolved = try cfg.resolve()
        XCTAssertEqual(resolved.name, "default")
        XCTAssertEqual(resolved.cluster.server, "https://127.0.0.1:6443")
        XCTAssertNotNil(resolved.user.clientCertificateData)
    }

    func testResolveUnknownContextFails() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("k3s-\(UUID()).yaml")
        try k3sYaml.write(to: tmp, atomically: true, encoding: .utf8)
        defer { try? FileManager.default.removeItem(at: tmp) }

        let cfg = try Kubeconfig.load(path: tmp.path)
        XCTAssertThrowsError(try cfg.resolve(contextName: "nope"))
    }

    func testJSONValueSubscripts() throws {
        let json = """
        {"metadata": {"name": "x", "labels": {"app": "demo"}}, "count": 3}
        """.data(using: .utf8)!
        let v = try JSONDecoder().decode(JSONValue.self, from: json)
        XCTAssertEqual(v["metadata"]?["name"]?.stringValue, "x")
        XCTAssertEqual(v["metadata"]?["labels"]?["app"]?.stringValue, "demo")
        XCTAssertEqual(v["count"]?.intValue, 3)
    }
}
