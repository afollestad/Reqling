import NIOWebSocket

/// What the session's loop handles, one at a time.
extension WebSocketSession {
    enum Input: Sendable {
        case frame(WebSocketFrame)
        case inboundEnded((any Error)?)
        case command(WebSocketCommand)
        /// From the keepalive timer `generation` started, so a tick queued just before a change is ignored.
        case keepaliveTick(generation: Int)
        case closeTimeout
        /// A frame handed to the channel went out, or no longer can.
        case settled(Outgoing?, wasWritten: Bool)
    }

    /// What a frame was, reported once it has gone out.
    enum Outgoing: Sendable {
        case message(index: Int)
        case ping(id: UInt64)
        case pong
        case close(code: UInt16?, reason: String)
    }

    /// Feeds each frame once `handled` says the one before it was, so a server that sends faster than that is held back
    /// by its own connection (`NIOAsyncChannel` stops reading) rather than queued without end.
    static func forward<Frames: AsyncSequence>(
        _ frames: Frames,
        to feed: AsyncStream<Input>.Continuation,
        awaiting handled: AsyncStream<Void>
    ) async where Frames.Element == WebSocketFrame {
        var handled = handled.makeAsyncIterator()
        do {
            for try await frame in frames {
                feed.yield(.frame(frame))
                await handled.next()
            }
            feed.yield(.inboundEnded(nil))
        } catch {
            feed.yield(.inboundEnded(error))
        }
    }
}
