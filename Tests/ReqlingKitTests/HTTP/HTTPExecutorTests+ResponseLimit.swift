import Foundation
@testable import ReqlingKit
import XCTest

/// Responses the server never ends, stopped at the executor's limit.
extension HTTPExecutorTests {
    func testABodyThatNeverEndsStopsAtTheLimit() async throws {
        let feed = StreamFeed()
        // Plain text would wait for more bytes, for URLSession to sniff.
        let server = try await start { _ in .stream(headers: [("Content-Type", "application/json")], feed: feed) }
        let prepared = try prepare(HTTPRequestSpec(url: server.baseURL))
        let task = Task { try await HTTPExecutor(responseLimit: 10).execute(prepared, tls: .default) }

        await feed.opened()
        try await feed.send("0123456")
        try await feed.send("789ABC")
        let response = try await task.value

        XCTAssertEqual(response.body.utf8Text, "0123456789")
        XCTAssertEqual(response.isCutOff, true)
        XCTAssertEqual(response.statusCode, 200)
        XCTAssertLessThan(response.duration, prepared.urlRequest.timeoutInterval, "Reqling ends it, not the timeout")
        XCTAssertNotNil(response.timing?.download)
    }

    func testABodyAsLongAsTheLimitIsWhole() async throws {
        let server = try await start { _ in .text("0123456789") }

        let response = try await HTTPExecutor(responseLimit: 10).execute(try prepare(HTTPRequestSpec(url: server.baseURL)), tls: .default)

        XCTAssertEqual(response.body.utf8Text, "0123456789")
        XCTAssertNil(response.isCutOff)
    }

    func testAnEventThatNeverEndsStopsItsStreamAtTheLimit() async throws {
        for endless in ["data: 0123456789", "data: 01234\ndata: 56789\n", "event: 0123456789A\n", "id: 0123456789A\n"] {
            let feed = StreamFeed()
            let server = try await start { _ in .stream(headers: [("Content-Type", "text/event-stream")], feed: feed) }
            let prepared = try prepare(HTTPRequestSpec(url: server.baseURL))
            let (events, delivered) = AsyncStream<HTTPStreamEvent>.makeStream()
            let task = Task {
                defer { delivered.finish() }
                return try await HTTPExecutor(responseLimit: 10).executeStreaming(prepared, tls: .default) { delivered.yield($0) }
            }

            await feed.opened()
            try await feed.send("data: 1\n\ndata: 2\n\n")
            try await feed.send(endless)
            let result = try await task.value

            guard case .stream(let head, .failed(let message), _) = result else {
                return XCTFail("\(endless): \(result)")
            }
            XCTAssertEqual(message, "The server sent an event longer than 10 bytes.")
            XCTAssertLessThan(head.duration, prepared.urlRequest.timeoutInterval, "Reqling ends it, not the timeout")
            var received: [String] = []
            for await case .event(let event, _, _, _) in events {
                received.append(event.data)
            }
            XCTAssertEqual(received, ["1", "2"], "The limit is each event's, not the stream's")
        }
    }
}
