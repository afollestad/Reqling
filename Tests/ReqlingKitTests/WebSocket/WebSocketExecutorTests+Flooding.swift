import Foundation
import NIOWebSocket
@testable import ReqlingKit
import Synchronization
import XCTest

/// A server that sends faster than Reqling handles it, or never reads, leaves nothing growing without end.
extension WebSocketExecutorTests {
    func testOnlyTheNewestPingWaitsForItsAnswer() async throws {
        let server = try await start(behavior: TestWebSocketServer.Behavior(echoes: false, reads: false))
        var frames = server.frames.makeAsyncIterator()
        var connection = try connect(server.url, keepalive: .seconds(30), commands: Self.moreThanBuffersHold + [.keepalive(.seconds(45))])
        // Once the interval has changed, the messages before it are waiting to go out.
        _ = await connection.nextControl()

        for payload in ["1", "2", "3"] {
            try await server.send(.server(.ping, Array(payload.utf8)))
        }
        try await server.send(.server(text: "done"))
        _ = await connection.next { if case .received = $0 { true } else { nil } }
        try await server.startReading()
        var pongs: [String] = []
        while pongs.last != "3", let frame = await frames.next() {
            if frame.opcode == .pong {
                pongs.append(frame.text)
            }
        }
        connection.task.cancel()
        _ = await connection.outcome

        XCTAssertEqual(pongs, ["1", "3"])
    }

    func testAFrameIsReadOnlyOnceTheOneBeforeItWasHandled() async {
        let (inputs, feed) = AsyncStream.makeStream(of: WebSocketSession.Input.self)
        let (handled, frameHandled) = AsyncStream.makeStream(of: Void.self)
        let counts = Mutex((read: [Int](), handled: 0))
        let frames = AsyncStream<WebSocketFrame> {
            counts.withLock {
                $0.read.append($0.handled)
                return $0.read.count < 4 ? .server(text: "") : nil
            }
        }

        async let forwarding: Void = WebSocketSession.forward(frames, to: feed, awaiting: handled)
        for await input in inputs {
            guard case .frame = input else {
                break
            }
            counts.withLock { $0.handled += 1 }
            frameHandled.yield()
        }
        await forwarding

        XCTAssertEqual(counts.withLock(\.read), [0, 1, 2, 3])
    }

    func testOnlyTheLatestOfTheServersPingsAndUnaskedPongsWaitsForTheReceiver() async {
        let buffer = LiveEventBuffer<WebSocketEvent>(messageLimit: 10, byteLimit: 100) { .omitted(sent: $0, received: $1) }
        let sink = WebSocketEventSink(buffer: buffer, now: { .distantPast })
        let events: [WebSocketControlEvent] = [.serverPinged, .pong(id: nil, roundTrip: nil), .pong(id: 1, roundTrip: 0)]
        for event in events + events {
            sink.control(event)
        }
        buffer.finish()

        var waiting: [WebSocketControlEvent] = []
        while let event = await buffer.next() {
            if case .control(let control, _) = event {
                waiting.append(control)
            }
        }

        XCTAssertEqual(waiting, [.pong(id: 1, roundTrip: 0)] + events)
    }
}
