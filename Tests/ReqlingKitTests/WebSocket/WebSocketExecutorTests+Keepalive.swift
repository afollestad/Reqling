import Foundation
@testable import ReqlingKit
import XCTest

/// Keepalive pings: when they go out, a missed pong, and an interval changed while the connection is open.
extension WebSocketExecutorTests {
    func testKeepalivePingsOnlyAfterSilenceAndAMissedPongDropsTheConnection() async throws {
        let sleeper = TestSleeper(returnsAtOnce: false)
        let server = try await start(behavior: TestWebSocketServer.Behavior(answersPings: false))
        var requests = sleeper.requests.makeAsyncIterator()
        let hello = WebSocketCommand.message(.text, Array("hi".utf8))
        var connection = try connect(server.url, keepalive: .seconds(30), sleeper: sleeper, commands: [hello])
        _ = await connection.next { if case .received = $0 { true } else { nil } }

        // Traffic since the last tick, so the first tick only resets.
        while await requests.next() != .seconds(30) {}
        sleeper.wake()
        _ = await requests.next()
        sleeper.wake()
        let ping = await connection.nextControl()
        _ = await requests.next()
        sleeper.wake()
        let outcome = await connection.outcome

        XCTAssertEqual(ping, .pingSent(id: 1), "The first ping comes only after a quiet interval")
        guard case .ended(.dropped(let message), _) = outcome else {
            return XCTFail("An unanswered keepalive drops the connection: \(outcome)")
        }
        XCTAssertTrue(message.contains("Keepalive ping 1"), message)
    }

    func testKeepaliveDropsAConnectionWhoseServerStopsReading() async throws {
        let sleeper = TestSleeper(returnsAtOnce: false)
        let server = try await start(behavior: TestWebSocketServer.Behavior(reads: false))
        let commands = Self.moreThanBuffersHold + [.keepalive(.seconds(45))]
        var connection = try connect(server.url, keepalive: .seconds(30), sleeper: sleeper, commands: commands)
        // Once the interval has changed, the messages before it are waiting to go out.
        _ = await connection.nextControl()
        let ticking = Task {
            for await _ in sleeper.requests {
                sleeper.wake()
            }
        }
        let outcome = await connection.outcome
        ticking.cancel()

        guard case .ended(.dropped(let message), _) = outcome else {
            return XCTFail("Nothing going out drops the connection: \(outcome)")
        }
        XCTAssertEqual(message, "Nothing could be sent for 45 s, so the connection counts as lost (1006).")
    }

    func testKeepaliveLetsASlowUploadGoOn() async throws {
        let sleeper = TestSleeper(returnsAtOnce: false)
        let server = try await start(behavior: TestWebSocketServer.Behavior(reads: false))
        var requests = sleeper.requests.makeAsyncIterator()
        let limit = 8 * 1024 * 1024
        let upload = WebSocketCommand.message(.binary, [UInt8](repeating: 0, count: limit))
        // Refused with a note, which says that what was queued before it has been handled.
        let marker = WebSocketCommand.message(.binary, [UInt8](repeating: 0, count: limit + 1))
        var connection = try connect(server.url, keepalive: .seconds(30), sleeper: sleeper, messageLimit: limit, commands: [upload, marker])
        _ = await connection.nextControl()
        while await requests.next() != .seconds(30) {}

        for reads in [true, false] {
            sleeper.wake()
            _ = await requests.next()
            connection.outbox.send(marker)
            _ = await connection.nextControl()
            if reads {
                try await server.read(atLeast: limit / 2)
            }
        }
        try await server.disconnect()
        let outcome = await connection.outcome

        guard case .ended(.dropped(let message), _) = outcome else {
            return XCTFail("Losing the connection drops it: \(outcome)")
        }
        XCTAssertFalse(message.contains("Nothing could be sent"), message)
    }

    func testAnsweredKeepalivePingsRecurEachQuietInterval() async throws {
        let sleeper = TestSleeper(returnsAtOnce: false)
        let server = try await start()
        var requests = sleeper.requests.makeAsyncIterator()
        var connection = try connect(server.url, keepalive: .seconds(30), sleeper: sleeper)
        _ = await connection.next()

        var controls: [WebSocketControlEvent] = []
        for _ in 0..<2 {
            while await requests.next() != .seconds(30) {}
            sleeper.wake()
            controls.append(await connection.nextControl() ?? .note("none"))
            controls.append(await connection.nextControl() ?? .note("none"))
        }
        connection.task.cancel()
        _ = await connection.outcome

        XCTAssertEqual(controls.map { if case .pong(let id, _) = $0 { "pong \(id ?? 0)" } else { "\($0)" } }, [
            "\(WebSocketControlEvent.pingSent(id: 1))", "pong 1", "\(WebSocketControlEvent.pingSent(id: 2))", "pong 2"
        ], "The pong to one keepalive never delays the next")
    }

    func testAKeepaliveChangedWhileOpenRestartsItsIntervalAndCanTurnItOff() async throws {
        let sleeper = TestSleeper(returnsAtOnce: false)
        let server = try await start()
        var requests = sleeper.requests.makeAsyncIterator()
        var connection = try connect(server.url, keepalive: .seconds(30), sleeper: sleeper)
        _ = await connection.next()
        while await requests.next() != .seconds(30) {}

        connection.outbox.send(.keepalive(.seconds(45)))
        connection.outbox.send(.keepalive(.seconds(45)))
        var controls = [await connection.nextControl() ?? .note("none")]
        while await requests.next() != .seconds(45) {}
        sleeper.wake()
        controls.append(await connection.nextControl() ?? .note("none"))
        controls.append(await connection.nextControl() ?? .note("none"))
        connection.outbox.send(.keepalive(nil))
        controls.append(await connection.nextControl() ?? .note("none"))
        connection.task.cancel()
        _ = await connection.outcome

        XCTAssertEqual(controls.map { if case .pong(let id, _) = $0 { "pong \(id ?? 0)" } else { "\($0)" } }, [
            "\(WebSocketControlEvent.note("Keepalive now pings after 45 s of silence."))",
            "\(WebSocketControlEvent.pingSent(id: 1))",
            "pong 1",
            "\(WebSocketControlEvent.note("Keepalive turned off."))"
        ], "One note for a repeated interval, and the first ping waits out the new one")
        XCTAssertFalse(sleeper.durations.drop { $0 != .seconds(45) }.contains(.seconds(30)), "The old interval's timer stops")
    }
}
