import GRPCCore
import GRPCNIOTransportHTTP2

/// A client that stays connected for as long as it lives, so calls reuse one
/// HTTP/2 connection instead of opening (and for TLS, handshaking) one each.
///
/// The connection opens lazily on the first call and reconnects on its own
/// after the server closes it. One that goes silent without closing is found
/// by ``UTxORPCEndpoint/keepaliveInterval``; calls have no time limit of their
/// own, so set `CallOptions.timeout` on those that must not wait that long.
///
/// Call ``close()`` to shut it down and wait for calls in flight; dropping the
/// last reference shuts it down without waiting.
///
/// ```swift
/// let connection = try UTxORPCConnection(endpoint: .unixSocket("/opt/cardano/socket/rpc.sock"))
/// let tip = try await connection.client.sync.readTip(Utxorpc_V1beta_Sync_ReadTipRequest())
/// await connection.close()
/// ```
public final class UTxORPCConnection: Sendable {
    /// The service clients, all over this one connection.
    public let client: UTxORPCClient<UTxORPCTransport<HTTP2ClientTransport.Posix>>

    private let running: RunningClient

    /// Sets up the connection to `endpoint`; it opens on the first call.
    ///
    /// - Throws: When the transport can't be created for the endpoint.
    public convenience init(endpoint: UTxORPCEndpoint) throws {
        try self.init(endpoint: endpoint, gracePeriod: .seconds(5))
    }

    /// - Parameter gracePeriod: How long shutting down waits for a connection that
    ///   is still being opened.
    init(endpoint: UTxORPCEndpoint, gracePeriod: Duration) throws {
        let transport = try endpoint.makeTransport()
        let grpc = GRPCClient(transport: transport, interceptors: endpoint.interceptors)
        client = UTxORPCClient(wrapping: grpc)
        running = RunningClient(grpc, transport: transport, gracePeriod: gracePeriod)
    }

    /// Stops new calls, lets calls in flight finish, then closes the connection.
    ///
    /// Calls still waiting for a connection get 5 seconds, then fail. Cancelling
    /// the task that waits here closes the connection at once and ends its calls.
    public func close() async {
        await running.close()
    }

    /// Closes the connection at once and ends its calls.
    func cancel() {
        running.cancel()
    }

    deinit {
        // Holds on to what is running, not to the connection.
        Task { [running] in await running.close() }
    }
}

/// A client and the task that runs its connections.
private struct RunningClient: Sendable {
    private let grpc: GRPCClient<UTxORPCTransport<HTTP2ClientTransport.Posix>>
    private let openCalls: OpenCalls
    private let gracePeriod: Duration
    private let connections: Task<Void, Never>

    init(
        _ grpc: GRPCClient<UTxORPCTransport<HTTP2ClientTransport.Posix>>,
        transport: UTxORPCTransport<HTTP2ClientTransport.Posix>,
        gracePeriod: Duration
    ) {
        self.grpc = grpc
        self.gracePeriod = gracePeriod
        openCalls = transport.openCalls
        // Ends once the client shuts down. A transport failure surfaces on each
        // call as an RPCError, so the task has nothing more to report.
        connections = Task {
            do {
                try await grpc.runConnections()
            } catch let error as RuntimeError where error.code == .clientIsStopped {
                // Shut down before this task ran, so the client never started the
                // transport. Calls may already be queued on it: run it once, already
                // shut down and cancelled, so that it fails them instead of leaving
                // them waiting forever.
                transport.beginGracefulShutdown()
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { try? await transport.connect() }
                    group.cancelAll()
                }
            } catch {}
        }
    }

    func cancel() {
        connections.cancel()
    }

    func close() async {
        grpc.beginGracefulShutdown()
        // The shutdown waits for a connection that is still being opened, which a
        // server that accepts it and then says nothing can put off forever. Calls
        // on an open connection may take as long as they need.
        let limit = Task {
            try await Task.sleep(for: gracePeriod)
            while !openCalls.isEmpty { try await Task.sleep(for: .milliseconds(100)) }
            connections.cancel()
        }
        await withTaskCancellationHandler {
            await connections.value
        } onCancel: {
            connections.cancel()
        }
        limit.cancel()
    }
}
