import Foundation
import GRPCCore
import Synchronization
import SwiftProtobuf
import Testing
import UTxORPC
import UTxORPCV1Alpha
@testable import UTxORPCClient

private func endpoint(_ port: Int, keepaliveInterval: Duration? = nil) -> UTxORPCEndpoint {
    UTxORPCEndpoint(target: .host("127.0.0.1", port: port), useTLS: false, keepaliveInterval: keepaliveInterval)
}

private let readTip = Utxorpc_V1beta_Sync_ReadTipRequest()

private func timeout(_ duration: Duration) -> CallOptions {
    var options = CallOptions.defaults
    options.timeout = duration
    return options
}

@Suite("Shutting down", .timeLimit(.minutes(1)))
struct ShutdownTests {
    @Test("close() returns although the server never completes the handshake", arguments: [true, false])
    func silentServer(withCall: Bool) async throws {
        let peer = try await RawHTTP2Peer(speaks: false)
        defer { peer.stop() }
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(300))
        if withCall {
            await #expect(throws: RPCError.self) {
                _ = try await connection.client.sync.readTip(readTip, options: timeout(.milliseconds(200)))
            }
        }
        #expect(await eventually { peer.connections == 1 })
        let start = ContinuousClock.now
        await connection.close()
        #expect(ContinuousClock.now - start < .seconds(5))
        #expect(await eventually { peer.closed == 1 })
    }

    @Test("A call that waits for a connection ends when close() gives up")
    func waitingCall() async throws {
        let peer = try await RawHTTP2Peer(speaks: false)
        defer { peer.stop() }
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(300))
        let call = Task { try await connection.client.sync.readTip(readTip) }
        #expect(await eventually { peer.connections == 1 })
        await connection.close()
        await #expect(throws: (any Error).self) { _ = try await call.value }
    }

    @Test("Cancelling the task that waits in close() closes the connection at once")
    func cancelledClose() async throws {
        let peer = try await RawHTTP2Peer(speaks: false)
        defer { peer.stop() }
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .seconds(3600))
        #expect(await eventually { peer.connections == 1 })
        let closing = Task { await connection.close() }
        closing.cancel()
        await closing.value
        #expect(await eventually { peer.closed == 1 })
    }

    @Test("Dropping the connection closes the socket")
    func dropped() async throws {
        let peer = try await RawHTTP2Peer(speaks: false)
        defer { peer.stop() }
        do {
            let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(300))
            #expect(await eventually { peer.connections == 1 })
            _ = connection
        }
        #expect(await eventually { peer.closed == 1 })
    }

    @Test("The scoped client returns although its body used a silent server")
    func scoped() async throws {
        let peer = try await RawHTTP2Peer(speaks: false)
        defer { peer.stop() }
        try await withUTxORPCClient(endpoint: endpoint(peer.port)) { client in
            _ = try? await client.sync.readTip(readTip, options: timeout(.milliseconds(200)))
        }
        #expect(await eventually { peer.closed == 1 })
        await #expect(throws: CancellationError.self) {
            try await withUTxORPCClient(endpoint: endpoint(peer.port)) { _ in throw CancellationError() }
        }
    }

    @Test("A call in flight may take longer than the grace period")
    func callInFlight() async throws {
        let peer = try await RawHTTP2Peer { connection, frame in
            if frame.type == RawHTTP2Peer.FrameType.headers {
                connection.channel.eventLoop.scheduleTask(in: .seconds(1)) { connection.succeed(frame.stream) }
            }
            return true
        }
        defer { peer.stop() }
        let seen = Mutex(false)
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(100))
        let call = Task {
            _ = try await connection.client.sync.readTip(readTip)
            seen.withLock { $0 = true }
        }
        #expect(await eventually { peer.connections == 1 })
        try await Task.sleep(for: .milliseconds(200))
        await connection.close()
        try await call.value
        #expect(seen.withLock { $0 })
    }

    @Test("No call is left waiting when the connection closes as it starts")
    func closedAtOnce() async throws {
        let peer = try await RawHTTP2Peer { connection, frame in
            if frame.type == RawHTTP2Peer.FrameType.headers { connection.succeed(frame.stream) }
            return true
        }
        defer { peer.stop() }
        try await withThrowingTaskGroup(of: Void.self) { group in
            for index in 0..<400 {
                group.addTask {
                    let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(300))
                    let call = Task { _ = try? await connection.client.sync.readTip(readTip) }
                    try await Task.sleep(for: .microseconds(index % 200))
                    await connection.close()
                    await call.value
                }
            }
            try await group.waitForAll()
        }
    }
}

@Suite("One shared connection", .timeLimit(.minutes(1)))
struct SharedConnectionTests {
    /// A peer that keeps the first stream open and answers the others with `answer`.
    private func peer(
        _ answer: @escaping @Sendable (RawHTTP2Peer.Connection, Int32) -> Void
    ) async throws -> RawHTTP2Peer {
        try await RawHTTP2Peer { connection, frame in
            if frame.type == RawHTTP2Peer.FrameType.headers, frame.stream > 1 { answer(connection, frame.stream) }
            return true
        }
    }

    /// Runs `body` while a FollowTip is open, and expects that to stay open.
    private func whileFollowing(
        _ peer: RawHTTP2Peer, _ body: (UTxORPCConnection) async throws -> Void
    ) async throws {
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(100))
        let ended = Mutex(false)
        let following = Task {
            defer { ended.withLock { $0 = true } }
            try await connection.client.sync.followTip(.init()) { response in
                for try await _ in response.messages {}
            }
        }
        #expect(await eventually { peer.connections == 1 })
        try await Task.sleep(for: .milliseconds(200))
        try await body(connection)
        try await Task.sleep(for: .milliseconds(100))
        #expect(!ended.withLock { $0 })
        #expect(peer.connections == 1)
        following.cancel()
        _ = await following.result
        await connection.close()
    }

    @Test("A long error text arrives and leaves other calls open", arguments: [20, 16_195, 20_000, 60_000])
    func longError(length: Int) async throws {
        let text = String(repeating: "m", count: length)
        let peer = try await peer { $0.fail($1, status: 2, message: text) }
        defer { peer.stop() }
        try await whileFollowing(peer) { connection in
            let error = await #expect(throws: RPCError.self) {
                _ = try await connection.client.sync.readTip(readTip)
            }
            #expect(error?.code == .unknown)
            #expect(error?.message == text)
        }
    }

    @Test("A server that sends a PING with every answer does not lose the connection")
    func pingPerCall() async throws {
        let peer = try await peer { connection, stream in
            connection.send(RawHTTP2Peer.FrameType.ping, [2, 4, 16, 16, 9, 14, 7, 7])
            connection.succeed(stream)
        }
        defer { peer.stop() }
        try await whileFollowing(peer) { connection in
            for _ in 0..<700 { _ = try await connection.client.sync.readTip(readTip) }
        }
    }

    @Test("A flood of PINGs still ends the connection")
    func pingFlood() async throws {
        let peer = try await RawHTTP2Peer { connection, frame in
            if frame.type == RawHTTP2Peer.FrameType.headers {
                for _ in 0..<30_000 { connection.send(RawHTTP2Peer.FrameType.ping, [0, 0, 0, 0, 0, 0, 0, 0]) }
            }
            return true
        }
        defer { peer.stop() }
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port), gracePeriod: .milliseconds(100))
        await #expect(throws: RPCError.self) {
            _ = try await connection.client.sync.readTip(readTip, options: timeout(.seconds(20)))
        }
        #expect(await eventually { peer.closed >= 1 })
        await connection.close()
    }

    @Test("Endpoints ask quiet connections for a sign of life")
    func keepaliveIsConfigured() throws {
        #expect(UTxORPCEndpoint.unixSocket("/x").keepaliveInterval == .seconds(320))
        #expect(throws: Never.self) { try endpoint(1, keepaliveInterval: nil).makeTransport() }
        #expect(throws: Never.self) { try endpoint(1, keepaliveInterval: .zero).makeTransport() }
    }

    @Test("A connection that went silent is replaced", .enabled(
        if: ProcessInfo.processInfo.environment["UTXORPC_SLOW_TESTS"] != nil, "takes 15 seconds"))
    func silentConnection() async throws {
        let peer = try await RawHTTP2Peer { connection, frame in
            guard connection.number > 1 else { return frame.type == RawHTTP2Peer.FrameType.settings }
            if frame.type == RawHTTP2Peer.FrameType.headers { connection.succeed(frame.stream) }
            return true
        }
        defer { peer.stop() }
        let connection = try UTxORPCConnection(endpoint: endpoint(peer.port, keepaliveInterval: .seconds(10)))
        await #expect(throws: RPCError.self) { _ = try await connection.client.sync.readTip(readTip) }
        // Calls made while the client notices the closed connection can still fail.
        var answered = false
        for _ in 0..<50 where !answered {
            answered = (try? await connection.client.sync.readTip(readTip)) != nil
            if !answered { try await Task.sleep(for: .milliseconds(100)) }
        }
        #expect(answered)
        #expect(peer.connections >= 2)
        await connection.close()
    }
}

@Suite("Deeply nested data")
struct DeepDataTests {
    private func page(depth: Int) throws -> [UInt8] {
        var data = Utxorpc_V1beta_Cardano_PlutusData.with { $0.boundedBytes = Data([1]) }
        for _ in 0..<depth {
            let inner = data
            data = .with { $0.array.items = [inner] }
        }
        return try Utxorpc_V1beta_Query_SearchUtxosResponse.with {
            $0.items = [.with { $0.nativeBytes = Data([1]) }, .with { $0.cardano.datum.payload = data }]
        }.serializedBytes()
    }

    @Test("Parsed data is read up to the documented depth, and is an error past it")
    func limit() throws {
        let page47 = try Utxorpc_V1beta_Query_SearchUtxosResponse(serializedBytes: page(depth: 47))
        #expect(page47.items.count == 2)
        #expect(throws: BinaryDecodingError.messageDepthLimit) {
            _ = try Utxorpc_V1beta_Query_SearchUtxosResponse(serializedBytes: page(depth: 48))
        }
    }
}

@Suite("Differences between v1alpha and v1beta")
struct WireDifferenceTests {
    @Test("A v1alpha info action reads as no action, as documented")
    func infoAction() throws {
        let alpha = Utxorpc_V1alpha_Cardano_GovernanceAction.with { $0.infoAction = 6 }
        let beta = try Utxorpc_V1beta_Cardano_GovernanceAction(serializedBytes: alpha.serializedBytes() as [UInt8])
        #expect(beta.governanceAction == nil)
        #expect(!beta.unknownFields.data.isEmpty)
    }
}
