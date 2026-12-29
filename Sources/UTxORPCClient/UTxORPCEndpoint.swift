import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2

/// Where a UTxO RPC server listens and how to reach it.
///
/// - A hosted or self-run server (Dolos, Demeter) listens on TCP, usually with TLS.
///   Hosted providers often want an API key header, for example Demeter's
///   `dmtr-api-key`.
/// - cardano-node 11.1.x serves UTxO RPC only on a Unix socket (`rpc.sock`, next to
///   `node.socket`), always in plaintext.
/// - cardano-node-api speaks only the older v1alpha API; set ``apiVersion`` to
///   `.v1alpha` for it.
public struct UTxORPCEndpoint: Sendable, Hashable {
    /// The address the server listens on.
    public enum Target: Sendable, Hashable {
        /// A host name or IP address and a TCP port.
        case host(String, port: Int)
        /// A Unix domain socket, such as a node's `rpc.sock`.
        case unixSocket(path: String)
    }

    /// The address the server listens on.
    public var target: Target
    /// Whether to connect over TLS. Unix sockets are always plaintext.
    public var useTLS: Bool
    /// Sent as gRPC metadata on every call. Keys must be lowercase.
    public var headers: [String: String]
    /// The API version the server speaks.
    public var apiVersion: UTxORPCAPIVersion
    /// How often to ask a quiet connection for a sign of life. One that does not
    /// answer is closed after at most 20 seconds more: its calls fail, and later calls open a
    /// new one. `nil` never asks.
    ///
    /// Until then a connection that has gone silent keeps getting every call, so
    /// set `CallOptions.timeout` on calls that must not wait. Many gRPC servers
    /// close connections that ask more than once in 5 minutes; use a shorter
    /// interval only with a server that allows it. Values under 10 seconds count
    /// as 10.
    public var keepaliveInterval: Duration?

    /// The interval endpoints have unless told otherwise. A little over the 5
    /// minutes that gRPC servers allow by default.
    public static let defaultKeepaliveInterval: Duration = .seconds(320)

    /// An endpoint from its parts.
    public init(
        target: Target,
        useTLS: Bool,
        headers: [String: String] = [:],
        apiVersion: UTxORPCAPIVersion = .v1beta,
        keepaliveInterval: Duration? = Self.defaultKeepaliveInterval
    ) {
        self.target = target
        self.useTLS = useTLS
        self.headers = headers
        self.apiVersion = apiVersion
        self.keepaliveInterval = keepaliveInterval
    }

    /// A node's local `rpc.sock`.
    public static func unixSocket(_ path: String) -> Self {
        Self(target: .unixSocket(path: path), useTLS: false)
    }

    /// Parses `https://host[:port]` (TLS, default port 443), `http://host[:port]`
    /// (plaintext, default port 80) or `unix:///path/to/rpc.sock`.
    public init(url: URL, headers: [String: String] = [:], apiVersion: UTxORPCAPIVersion = .v1beta) throws {
        switch url.scheme?.lowercased() {
        case "unix":
            guard !url.path.isEmpty else { throw UTxORPCClientError.invalidURL(url) }
            self.init(target: .unixSocket(path: url.path), useTLS: false, headers: headers, apiVersion: apiVersion)
        case "https":
            guard let host = url.host, !host.isEmpty else { throw UTxORPCClientError.invalidURL(url) }
            self.init(target: .host(host, port: url.port ?? 443), useTLS: true, headers: headers, apiVersion: apiVersion)
        case "http":
            guard let host = url.host, !host.isEmpty else { throw UTxORPCClientError.invalidURL(url) }
            self.init(target: .host(host, port: url.port ?? 80), useTLS: false, headers: headers, apiVersion: apiVersion)
        default:
            throw UTxORPCClientError.invalidURL(url)
        }
    }

    func makeTransport() throws -> UTxORPCTransport<HTTP2ClientTransport.Posix> {
        let resolvable: any ResolvableTarget
        switch target {
        case .host(let host, let port):
            resolvable = .dns(host: host, port: port)
        case .unixSocket(let path):
            resolvable = .unixDomainSocket(path: path)
        }
        let transport = try HTTP2ClientTransport.Posix(
            target: resolvable,
            transportSecurity: useTLS ? .tls : .plaintext,
            config: .defaults {
                // Some gRPC servers (grpc-go up to 1.86) send a PING for almost every
                // call. The transport's default limit of 200 control frames in 10 s
                // would close a busy connection, with every call open on it.
                $0.http2.rateLimits.controlFrames = RateLimit(maxCount: 10_000, window: .seconds(1))
                // Servers send a failed call's text in the trailers, and a failed
                // script's text can be long. Over this limit (16 KiB by default) the
                // client closes the connection, with every call open on it.
                $0.http2.maxHeaderListSize = 256 * 1024
                // Without calls too: the transport does not take keepalive up again
                // for a call that opens after a time without any. The timeout has to be
                // shorter than the interval, because every ping starts it anew.
                $0.connection.keepalive = keepaliveInterval.map {
                    let interval = max($0, .seconds(10))
                    return .init(time: interval, timeout: min(interval / 2, .seconds(20)), allowWithoutCalls: true)
                }
            }
        )
        return UTxORPCTransport(wrapping: transport, apiVersion: apiVersion)
    }

    var interceptors: [any ClientInterceptor] {
        headers.isEmpty ? [] : [HeaderInterceptor(headers: headers)]
    }
}

/// Errors from setting up a UTxO RPC connection.
public enum UTxORPCClientError: Error, Sendable, Equatable {
    /// The URL has no host, or a scheme other than `https`, `http` or `unix`.
    case invalidURL(URL)
}

/// Adds fixed metadata (API keys) to every request.
struct HeaderInterceptor: ClientInterceptor {
    let headers: [String: String]

    func intercept<Input: Sendable, Output: Sendable>(
        request: StreamingClientRequest<Input>,
        context: ClientContext,
        next: (StreamingClientRequest<Input>, ClientContext) async throws -> StreamingClientResponse<Output>
    ) async throws -> StreamingClientResponse<Output> {
        var request = request
        for (key, value) in headers {
            request.metadata.addString(value, forKey: key.lowercased())
        }
        return try await next(request, context)
    }
}
