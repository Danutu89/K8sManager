// swift-tools-version: 5.9
import PackageDescription

let package = Package(
    name: "K8sManager",
    // macOS 14 lets us use the @Observable macro and NavigationSplitView features.
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "KubeClient", targets: ["KubeClient"]),
        .executable(name: "k8sm", targets: ["k8sm"]),
        .executable(name: "K8sManagerApp", targets: ["K8sManagerApp"]),
    ],
    dependencies: [
        // HTTP + streaming + mTLS via NIOSSL.
        .package(url: "https://github.com/swift-server/async-http-client.git", from: "1.21.0"),
        // Kubeconfig YAML.
        .package(url: "https://github.com/jpsim/Yams.git", from: "5.1.0"),
        // CLI.
        .package(url: "https://github.com/apple/swift-argument-parser.git", from: "1.3.0"),
        // WebSocket client with custom TLS support — for `kubectl exec`-style streams.
        .package(url: "https://github.com/vapor/websocket-kit.git", from: "2.14.0"),
        // Drop-in xterm-compatible terminal NSView.
        .package(url: "https://github.com/migueldeicaza/SwiftTerm.git", from: "1.2.0"),
    ],
    targets: [
        .target(
            name: "KubeClient",
            dependencies: [
                .product(name: "AsyncHTTPClient", package: "async-http-client"),
                .product(name: "Yams", package: "Yams"),
                .product(name: "WebSocketKit", package: "websocket-kit"),
            ]
        ),
        .executableTarget(
            name: "k8sm",
            dependencies: [
                "KubeClient",
                .product(name: "ArgumentParser", package: "swift-argument-parser"),
            ]
        ),
        .executableTarget(
            name: "K8sManagerApp",
            dependencies: [
                "KubeClient",
                .product(name: "SwiftTerm", package: "SwiftTerm"),
            ]
        ),
        .testTarget(
            name: "KubeClientTests",
            dependencies: ["KubeClient"]
        ),
    ]
)
