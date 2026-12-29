import GRPCCore
import Synchronization

/// The UTxO RPC API version a server speaks.
public enum UTxORPCAPIVersion: String, Sendable, Hashable, CaseIterable {
    /// The current API, served by cardano-node, Dolos, Demeter and Dingo.
    case v1beta
    /// The older API, the only one cardano-node-api serves.
    case v1alpha
}

/// A transport that sends the v1beta clients' calls to the services of the API
/// version the server speaks.
///
/// v1alpha's messages share almost all of v1beta's field numbers and types, so
/// the v1beta clients read and write them unchanged, with three gaps in parsed
/// blocks and transactions:
/// - A v1alpha mint quantity (`Asset.mint_coin`) reads as 0. Output quantities
///   read correctly.
/// - v1alpha puts redeemers on `Multiasset` and `TxInput` only, so
///   `WitnessSet.redeemers` is empty.
/// - A v1alpha governance info action is a number, where v1beta has a message,
///   so `GovernanceAction.governanceAction` is `nil` for it.
///
/// Native CBOR (`AnyUtxoData.nativeBytes`, `AnyChainBlock.nativeBytes`) is
/// unaffected. For exact v1alpha fields, use the `UTxORPCV1Alpha` clients.
/// Calls to services outside `utxorpc.v1beta`, such as cardano-node's own
/// `cardano.rpc.Node`, pass through unchanged.
public struct UTxORPCTransport<Base: ClientTransport>: ClientTransport {
    public typealias Bytes = Base.Bytes

    /// The transport the calls travel over.
    public let base: Base
    /// The API version the server speaks.
    public let apiVersion: UTxORPCAPIVersion
    /// The calls that have a stream to the server.
    let openCalls = OpenCalls()

    /// Wraps `base`, sending calls to the services of `apiVersion`.
    public init(wrapping base: Base, apiVersion: UTxORPCAPIVersion) {
        self.base = base
        self.apiVersion = apiVersion
    }

    public var retryThrottle: RetryThrottle? { base.retryThrottle }

    public func connect() async throws {
        try await base.connect()
    }

    public func beginGracefulShutdown() {
        base.beginGracefulShutdown()
    }

    public func withStream<T: Sendable>(
        descriptor: MethodDescriptor,
        options: CallOptions,
        _ closure: (_ stream: RPCStream<Inbound, Outbound>, _ context: ClientContext) async throws -> T
    ) async throws -> T {
        try await base.withStream(descriptor: route(descriptor), options: options) { stream, context in
            openCalls.add(1)
            defer { openCalls.add(-1) }
            return try await closure(stream, context)
        }
    }

    public func config(forMethod descriptor: MethodDescriptor) -> MethodConfig? {
        base.config(forMethod: route(descriptor))
    }

    /// The method `descriptor` names on a server speaking ``apiVersion``.
    func route(_ descriptor: MethodDescriptor) -> MethodDescriptor {
        let prefix = "utxorpc.v1beta."
        let service = descriptor.service.fullyQualifiedService
        guard apiVersion != .v1beta, service.hasPrefix(prefix) else { return descriptor }
        return MethodDescriptor(
            fullyQualifiedService: "utxorpc.\(apiVersion.rawValue)." + service.dropFirst(prefix.count),
            method: descriptor.method,
            type: descriptor.type
        )
    }
}

/// Counts the calls that have a stream to the server, as opposed to those still
/// waiting for a connection.
final class OpenCalls: Sendable {
    private let count = Atomic(0)

    var isEmpty: Bool { count.load(ordering: .sequentiallyConsistent) == 0 }

    func add(_ change: Int) {
        count.add(change, ordering: .sequentiallyConsistent)
    }
}
