import Foundation
import NIOCore
import NIOPosix
import Synchronization

/// A peer on 127.0.0.1 that speaks HTTP/2 byte by byte, for answers a gRPC server library
/// would not send. Header blocks are literals, so no HPACK state is needed.
final class RawHTTP2Peer: Sendable {
    struct Record {
        var connections = 0
        var closed = 0
        var pings = 0
    }

    struct Frame: Sendable {
        let type: UInt8
        let flags: UInt8
        let stream: Int32
        let payload: [UInt8]
    }

    enum FrameType {
        static let data: UInt8 = 0, headers: UInt8 = 1, settings: UInt8 = 4, ping: UInt8 = 6, continuation: UInt8 = 9
    }

    /// One connection, seen from the peer.
    struct Connection: Sendable {
        let channel: any Channel
        let number: Int

        func send(_ type: UInt8, flags: UInt8 = 0, stream: Int32 = 0, _ payload: [UInt8] = []) {
            var buffer = channel.allocator.buffer(capacity: payload.count + 9)
            buffer.writeInteger(UInt8(payload.count >> 16))
            buffer.writeInteger(UInt16(payload.count & 0xFFFF))
            buffer.writeInteger(type)
            buffer.writeInteger(flags)
            buffer.writeInteger(stream)
            buffer.writeBytes(payload)
            channel.writeAndFlush(buffer, promise: nil)
        }

        /// Sends a header block, in several frames when it is long.
        func sendHeaders(_ fields: [(String, String)], stream: Int32, end: Bool) {
            var rest = fields.flatMap { field -> [UInt8] in
                [0] + Self.string(field.0) + Self.string(field.1)
            }[...]
            var type = FrameType.headers
            repeat {
                let piece = Array(rest.prefix(16_384))
                rest = rest.dropFirst(16_384)
                let flags: UInt8 = (rest.isEmpty ? 0x4 : 0) | (end && type == FrameType.headers ? 0x1 : 0)
                send(type, flags: flags, stream: stream, piece)
                type = FrameType.continuation
            } while !rest.isEmpty
        }

        /// Answers a call with `status` and no message.
        func fail(_ stream: Int32, status: Int, message: String) {
            sendHeaders([
                (":status", "200"), ("content-type", "application/grpc"),
                ("grpc-status", "\(status)"), ("grpc-message", message),
            ], stream: stream, end: true)
        }

        /// Answers a call with one empty message.
        func succeed(_ stream: Int32) {
            sendHeaders([(":status", "200"), ("content-type", "application/grpc")], stream: stream, end: false)
            send(FrameType.data, stream: stream, [0, 0, 0, 0, 0])
            sendHeaders([("grpc-status", "0")], stream: stream, end: true)
        }

        private static func string(_ value: String) -> [UInt8] {
            let bytes = Array(value.utf8)
            guard bytes.count >= 127 else { return [UInt8(bytes.count)] + bytes }
            var length: [UInt8] = [127]
            var rest = bytes.count - 127
            while rest >= 128 {
                length.append(UInt8(rest % 128) | 128)
                rest /= 128
            }
            return length + [UInt8(rest)] + bytes
        }
    }

    let port: Int
    private let channel: any Channel
    private let record: Box

    final class Box: Sendable { let value = Mutex(Record()) }

    var connections: Int { record.value.withLock { $0.connections } }
    var closed: Int { record.value.withLock { $0.closed } }

    /// - Parameters:
    ///   - speaks: Whether the peer says anything at all.
    ///   - onFrame: Called for every frame. PINGs and SETTINGS are acknowledged when it returns `true`.
    init(
        speaks: Bool = true,
        onFrame: @escaping @Sendable (Connection, Frame) -> Bool = { _, _ in true }
    ) async throws {
        let record = Box()
        self.record = record
        channel = try await ServerBootstrap(group: MultiThreadedEventLoopGroup.singleton)
            .childChannelInitializer { channel in
                let number = record.value.withLock { $0.connections += 1; return $0.connections }
                channel.closeFuture.whenComplete { _ in record.value.withLock { $0.closed += 1 } }
                return channel.eventLoop.makeCompletedFuture {
                    try channel.pipeline.syncOperations.addHandler(
                        Handler(number: number, speaks: speaks, onFrame: onFrame))
                }
            }
            .bind(host: "127.0.0.1", port: 0).get()
        port = channel.localAddress!.port!
    }

    func stop() { channel.close(promise: nil) }

    private final class Handler: ChannelInboundHandler {
        typealias InboundIn = ByteBuffer

        private let number: Int
        private let speaks: Bool
        private let onFrame: @Sendable (Connection, Frame) -> Bool
        private var received = ByteBuffer()
        private var hasPreface = false

        init(number: Int, speaks: Bool, onFrame: @escaping @Sendable (Connection, Frame) -> Bool) {
            self.number = number
            self.speaks = speaks
            self.onFrame = onFrame
        }

        func channelActive(context: ChannelHandlerContext) {
            if speaks { Connection(channel: context.channel, number: number).send(FrameType.settings) }
        }

        func channelRead(context: ChannelHandlerContext, data: NIOAny) {
            guard speaks else { return }
            received.writeImmutableBuffer(unwrapInboundIn(data))
            if !hasPreface {
                guard received.readableBytes >= 24 else { return }
                received.moveReaderIndex(forwardBy: 24)
                hasPreface = true
            }
            let connection = Connection(channel: context.channel, number: number)
            while let head = received.getBytes(at: received.readerIndex, length: 9) {
                let length = Int(head[0]) << 16 | Int(head[1]) << 8 | Int(head[2])
                guard received.readableBytes >= 9 + length else { return }
                received.moveReaderIndex(forwardBy: 9)
                let stream = head[5...].reduce(Int32(0)) { $0 << 8 | Int32($1) }
                let frame = Frame(type: head[3], flags: head[4], stream: stream, payload: received.readBytes(length: length)!)
                let answers = onFrame(connection, frame)
                if answers, frame.flags & 1 == 0, [FrameType.settings, FrameType.ping].contains(frame.type) {
                    connection.send(frame.type, flags: 1, frame.type == FrameType.ping ? frame.payload : [])
                }
            }
        }
    }
}

/// Waits until `condition` holds, for at most `limit`.
func eventually(within limit: Duration = .seconds(5), _ condition: () -> Bool) async -> Bool {
    let deadline = ContinuousClock.now + limit
    while !condition() {
        if ContinuousClock.now > deadline { return false }
        try? await Task.sleep(for: .milliseconds(5))
    }
    return true
}
