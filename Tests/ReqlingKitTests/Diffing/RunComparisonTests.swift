import Foundation
import ReqlingKit
import XCTest

final class RunComparisonTests: XCTestCase {
    /// JSON is compared re-indented and headers sorted, so only real changes show.
    func testHTTPRunsCompareByContentNotLayout() throws {
        let older = exchange(body: #"{"id":1,"name":"Ada"}"#, headers: [("X-B", "2"), ("Content-Type", "application/json")])
        let newer = exchange(body: "{\n  \"id\": 1,\n  \"name\": \"Grace\"\n}", headers: [("Content-Type", "application/json"), ("X-B", "2")])

        let comparison = try RunComparer.compare(older, newer)

        XCTAssertEqual(comparison.sections.map(\.title), ["Body", "Headers", "Request"])
        XCTAssertEqual(comparison.sections.map(\.hasChanges), [true, false, false])
        guard case .diff(let body) = comparison.sections[0].content else {
            return XCTFail("a text body diffs")
        }
        XCTAssertEqual([body.addedCount, body.removedCount], [1, 1])
    }

    func testTextThatOnlyStartsLikeJSONComparesAsItIs() throws {
        func hasChanges(_ older: String, _ newer: String, contentType: String = "text/plain") throws -> Bool {
            let runs = [older, newer].map { exchange(body: $0, headers: [("Content-Type", contentType)]) }
            return try RunComparer.compare(runs[0], runs[1]).sections[0].hasChanges
        }

        XCTAssertTrue(try hasChanges("[info] ready", "[info]  ready"))
        XCTAssertFalse(try hasChanges("[1,2]", "[1, 2]"))
        XCTAssertFalse(try hasChanges("[NaN,1]", "[NaN, 1]", contentType: "application/json"), "Declared")
        XCTAssertFalse(try hasChanges(#"{"a":[1,"b"#, #"{"a": [1, "b"#), "Cut short")
    }

    func testSentJSONComparesByContentWhenDeclaredOrMasked() throws {
        func hasChanges(_ older: String, _ newer: String, contentType: String) throws -> Bool {
            let runs = [older, newer].map { body in
                var exchange = exchange(body: "", headers: [])
                exchange.request?.headers = [KeyValuePair(key: "content-type", value: contentType)]
                exchange.request?.bodyPreview = body
                return exchange
            }
            return try RunComparer.compare(runs[0], runs[1]).sections[2].hasChanges
        }

        XCTAssertFalse(try hasChanges(#"{"pin":••••••}"#, #"{"pin": ••••••}"#, contentType: "text/plain"))
        XCTAssertFalse(try hasChanges(#"{"pin":••••••42}"#, #"{"pin": ••••••42}"#, contentType: "text/plain"))
        XCTAssertFalse(try hasChanges("[1,]", "[1, ]", contentType: "application/json"))
        XCTAssertTrue(try hasChanges("[1,]", "[1, ]", contentType: "text/plain"))
    }

    func testACancelledComparisonThrowsEvenWithNothingToDiff() async {
        let run = exchange(body: "same", headers: [])
        let result = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try RunComparer.compare(run, run)
        }.result

        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError) }
    }

    /// An agent can send a body with a variable left unresolved.
    func testASentBodyKeepsItsTemplatesWhole() throws {
        func sending(_ body: String) -> RequestExchange {
            var exchange = exchange(body: "", headers: [("Content-Type", "text/plain")])
            exchange.request?.bodyPreview = body
            return exchange
        }

        let comparison = try RunComparer.compare(sending(#"{"id":{{userId}}}"#), sending(#"{"id": 7}"#))

        guard case .diff(let request) = comparison.sections[2].content else {
            return XCTFail("A request diffs as text")
        }
        let lines = String(bytes: request.text.bytes, encoding: .utf8)?.components(separatedBy: "\n")
        XCTAssertEqual(lines?.suffix(4), ["{", "  \"id\": {{userId}}", "  \"id\": 7", "}"])
        let plain = try RunComparer.compare(sending("{{greeting}} {{name}}"), sending("{{greeting}}  {{name}}"))
        XCTAssertTrue(plain.sections[2].hasChanges, "A template's brace isn't JSON's")

        func connection(sending text: String) -> RequestExchange {
            var exchange = exchange(body: "", headers: [])
            let message = WebSocketMessageRecord(direction: .sent, format: .text, text: text)
            exchange.outcome = .webSocket(WebSocketRecord(url: "wss://x", entries: [
                WebSocketEntry(sequence: 0, offset: 0, kind: .message(message))
            ]))
            return exchange
        }
        let messages = try RunComparer.compare(connection(sending: #"{"id":{{userId}}7}"#), connection(sending: #"{"id": {{userId}}7}"#))
        XCTAssertFalse(messages.sections[0].hasChanges)
    }

    /// A stream compares as its events, one heading per event with its JSON re-indented, and the notes between.
    func testEventStreamsCompareTheirEvents() throws {
        func stream(_ data: String) -> RequestExchange {
            var exchange = exchange(body: Data(), headers: [KeyValuePair(key: "Content-Type", value: "text/event-stream")])
            if case .response(var response) = exchange.outcome {
                response.eventStream = EventStreamRecord(entries: [
                    EventStreamEntry(sequence: 0, offset: 0, kind: .event(ServerSentEvent(type: "tick", id: "7", data: data))),
                    EventStreamEntry(sequence: 1, offset: 1, kind: .note("Reconnected"))
                ])
                exchange.outcome = .response(response)
            }
            return exchange
        }

        let comparison = try RunComparer.compare(stream(#"{"n":1}"#), stream("{\n  \"n\": 2\n}"))

        XCTAssertEqual(comparison.sections.map(\.title), ["Events", "Headers", "Request"])
        guard case .diff(let events) = comparison.sections[0].content else {
            return XCTFail("Events diff as text")
        }
        let lines = String(bytes: events.text.bytes, encoding: .utf8)?.components(separatedBy: "\n")
        XCTAssertEqual(lines, ["event: tick · id: 7", "{", "  \"n\": 1", "  \"n\": 2", "}", "", "— Reconnected"])
        XCTAssertEqual([events.addedCount, events.removedCount], [1, 1])
    }

    func testBinaryBodiesSayOnlyWhetherTheyMatch() throws {
        let png = Data([0x89, 0x50, 0x4E, 0x47, 0xFF, 0xFE])
        let comparison = try RunComparer.compare(
            exchange(body: png, contentType: "image/png"),
            exchange(body: png + Data([0x00]), contentType: "image/png")
        )

        guard case .binary(let identical) = comparison.sections[0].content else {
            return XCTFail("an image body compares as bytes")
        }
        XCTAssertFalse(identical)
    }

    func testGRPCCallsCompareMessagesMetadataAndTheCall() throws {
        let request = GRPCMessageEvent(direction: .sent, offset: 0, json: #"{"text":"hi"}"#, byteCount: 4, sequence: 0)
        func call(reply: String, status: GRPCStatusRecord) -> RequestExchange {
            let reply = GRPCMessageEvent(direction: .received, offset: 0.1, json: reply, byteCount: 4, sequence: 1)
            let record = GRPCCallRecord(target: "localhost:1", method: "chat.Echo/Say", kind: .unary, events: [request, reply], status: status)
            return RequestExchange(
                projectID: ProjectID(), requestID: RequestNodeID(), startedAt: Date(), environmentName: nil, request: nil, outcome: .grpc(record)
            )
        }

        let comparison = try RunComparer.compare(
            call(reply: #"{"text":"hi"}"#, status: GRPCStatusRecord(code: 0, name: "OK", message: "")),
            call(reply: #"{"text":"hi"}"#, status: GRPCStatusRecord(code: 14, name: "UNAVAILABLE", message: "down"))
        )

        XCTAssertEqual(comparison.sections.map(\.title), ["Messages", "Metadata", "Request"])
        XCTAssertEqual(comparison.sections.map(\.hasChanges), [false, true, false])
    }

    private func exchange(body: String, headers: [(String, String)]) -> RequestExchange {
        exchange(body: Data(body.utf8), headers: headers.map { KeyValuePair(key: $0.0, value: $0.1) })
    }

    private func exchange(body: Data, contentType: String) -> RequestExchange {
        exchange(body: body, headers: [KeyValuePair(key: "Content-Type", value: contentType)])
    }

    private func exchange(body: Data, headers: [KeyValuePair]) -> RequestExchange {
        let startedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let response = HTTPResponseRecord(
            statusCode: 200, headers: headers, body: body, url: "https://example.test", startedAt: startedAt, duration: 0.1
        )
        let sent = ResolvedHTTPRequest(method: "GET", url: "https://example.test", headers: [], bodyPreview: nil, bodyByteCount: 0)
        return RequestExchange(
            projectID: ProjectID(),
            requestID: RequestNodeID(),
            startedAt: startedAt,
            environmentName: nil,
            request: sent,
            outcome: .response(response)
        )
    }
}
