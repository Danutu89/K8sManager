import Foundation
import NIOCore
import NIOSSL
import NIOPosix
import NIOHTTP1
import WebSocketKit

/// A live exec session into a container. Bytes you write via ``send`` go to
/// stdin; bytes the container writes to stdout/stderr come out of ``output``.
///
/// Wire protocol: subprotocol `v4.channel.k8s.io`. Every WebSocket binary frame
/// is one byte of channel ID followed by the payload:
///   0 = stdin  (us → server)
///   1 = stdout (server → us)
///   2 = stderr (server → us)
///   3 = error  (server → us, JSON Status)
///   4 = resize (us → server, JSON {"Width":w,"Height":h})
public final class ExecSession: @unchecked Sendable {
    public enum Channel: UInt8 {
        case stdin = 0, stdout = 1, stderr = 2, error = 3, resize = 4
    }

    public enum OutputFrame: Sendable {
        case stdout(Data)
        case stderr(Data)
        case error(String)
        case closed
    }

    private let websocket: WebSocket
    private let outputContinuation: AsyncStream<OutputFrame>.Continuation
    public let output: AsyncStream<OutputFrame>

    fileprivate init(websocket: WebSocket) {
        self.websocket = websocket
        var cont: AsyncStream<OutputFrame>.Continuation!
        self.output = AsyncStream { c in cont = c }
        self.outputContinuation = cont
    }

    /// Install the binary/text/close callbacks. **Must be called from the
    /// websocket's event loop** — WebSocketKit's setters use NIOLoopBound
    /// internally and assert that constraint.
    fileprivate func installCallbacks() {
        websocket.onBinary { [outputContinuation] _, buffer in
            var buf = buffer
            guard let channelByte: UInt8 = buf.readInteger() else { return }
            let payload = Data(buf.readableBytesView)
            switch Channel(rawValue: channelByte) {
            case .stdout: outputContinuation.yield(.stdout(payload))
            case .stderr: outputContinuation.yield(.stderr(payload))
            case .error:
                let msg = String(data: payload, encoding: .utf8) ?? "<error>"
                outputContinuation.yield(.error(msg))
            default: break
            }
        }
        // Some servers send the channel byte as a text frame for the initial
        // handshake; handle defensively.
        websocket.onText { [outputContinuation] _, text in
            outputContinuation.yield(.stdout(Data(text.utf8)))
        }
        websocket.onClose.whenComplete { [outputContinuation] _ in
            outputContinuation.yield(.closed)
            outputContinuation.finish()
        }
    }

    /// Send bytes as stdin.
    public func send(_ data: Data) {
        var buf = ByteBufferAllocator().buffer(capacity: data.count + 1)
        buf.writeInteger(Channel.stdin.rawValue)
        buf.writeBytes(data)
        websocket.send(raw: buf.readableBytesView, opcode: .binary)
    }

    /// Tell the server the TTY was resized.
    public func resize(cols: Int, rows: Int) {
        struct Size: Encodable { let Width: Int; let Height: Int }
        guard let json = try? JSONEncoder().encode(Size(Width: cols, Height: rows)) else { return }
        var buf = ByteBufferAllocator().buffer(capacity: json.count + 1)
        buf.writeInteger(Channel.resize.rawValue)
        buf.writeBytes(json)
        websocket.send(raw: buf.readableBytesView, opcode: .binary)
    }

    public func close() async {
        try? await websocket.close()
    }
}

extension KubeClient {
    /// Open an exec session against a pod's container.
    ///
    /// `command` is the argv. For an interactive shell, pass `["sh"]` or
    /// `["/bin/bash"]` and `tty: true`.
    public func exec(
        namespace: String,
        pod: String,
        container: String?,
        command: [String],
        tty: Bool = true
    ) async throws -> ExecSession {
        // Build wss:// URL with query.
        guard var components = URLComponents(string: serverURL) else {
            throw KubeError.invalidServerURL(serverURL)
        }
        // Force wss scheme.
        components.scheme = (components.scheme == "https") ? "wss" : "ws"
        components.path = "/api/v1/namespaces/\(namespace)/pods/\(pod)/exec"
        var items: [URLQueryItem] = [
            URLQueryItem(name: "stdin", value: "true"),
            URLQueryItem(name: "stdout", value: "true"),
            URLQueryItem(name: "stderr", value: "true"),
            URLQueryItem(name: "tty", value: tty ? "true" : "false"),
        ]
        if let c = container { items.append(URLQueryItem(name: "container", value: c)) }
        for arg in command { items.append(URLQueryItem(name: "command", value: arg)) }
        components.queryItems = items
        guard let url = components.url else {
            throw KubeError.invalidServerURL(serverURL)
        }

        // Build a WebSocketClient configuration that shares our TLS posture.
        let tls = currentTLSConfiguration
        let configuration = WebSocketClient.Configuration(
            tlsConfiguration: tls,
            maxFrameSize: 1 << 20  // 1 MiB; exec doesn't need bigger
        )
        let group = MultiThreadedEventLoopGroup.singleton

        // Auth header + subprotocol.
        var headers = HTTPHeaders()
        headers.add(name: "Sec-WebSocket-Protocol", value: "v4.channel.k8s.io")
        applyAuthForExec(&headers)

        // We resolve the promise with a fully-configured ExecSession so the
        // onBinary/onText/onClose setters happen on the WebSocket's event
        // loop (their NIOLoopBound storage asserts that). Doing it after
        // `await promise` would land us on a Swift Concurrency executor and
        // trip the precondition.
        let promise = group.next().makePromise(of: ExecSession.self)
        let connectFuture = WebSocket.connect(
            to: url.absoluteString,
            headers: headers,
            configuration: configuration,
            on: group
        ) { ws in
            let session = ExecSession(websocket: ws)
            session.installCallbacks()
            promise.succeed(session)
        }
        connectFuture.cascadeFailure(to: promise)

        return try await promise.futureResult.get()
    }
}
