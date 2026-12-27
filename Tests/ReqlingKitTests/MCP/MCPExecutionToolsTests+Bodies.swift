import Foundation
import MCP
@testable import ReqlingKit
import XCTest

extension MCPExecutionToolsTests {
    /// What the tool returns for a response of `body`.
    private func response(_ body: Data) async throws -> [String: Value] {
        let server = try await TestHTTPServer.start { _ in .reply(status: .ok, body: body) }
        let result = try await execute(["variables": ["baseUrl": .string(server.baseURL)]])
        try await server.shutdown()
        return try XCTUnwrap(result["response"]?.objectValue)
    }

    func testASecretTheCutSplitsIsMasked() async throws {
        let shown = String(repeating: "a", count: MCPExecutionTools.bodyLimit - 4)
        for rest in ["", String(repeating: "b", count: MCPExecutionTools.bodyLimit)] {
            let response = try await response(Data((shown + "t0ken-secret" + rest).utf8))

            XCTAssertEqual(response["body"]?.stringValue == shown + "•", true, response["body"]?.stringValue?.suffix(20).description ?? "none")
            XCTAssertEqual(response["truncated"], true)
        }
    }

    func testABodyThatMaskingShortensIsStillMaskedWhereItIsCut() {
        let secret = String(repeating: "s", count: 1_000)
        let mask = SecretMask(secrets: [secret])
        for count in [100, 1_000] {
            let body = Data(String(repeating: secret + ",", count: count).utf8)

            let described = MCPExecutionTools.describe(body: body, mask: mask)

            XCTAssertEqual(described.entries["body"], .string(String(repeating: TemplateResolver.mask + ",", count: count)))
            XCTAssertFalse(described.isCut)
        }

        // Its first part to be masked ends 900 characters into a secret, and shortens to just over the limit.
        let saved = secret.utf8.count - TemplateResolver.mask.utf8.count
        let count = (2 * MCPExecutionTools.cutMargin - 100) / saved
        let filler = MCPExecutionTools.bodyLimit + 2 * MCPExecutionTools.cutMargin - count * secret.utf8.count - 900
        let text = String(repeating: secret, count: count) + String(repeating: "a", count: filler) + secret + String(repeating: "b", count: 500_000)

        let described = MCPExecutionTools.describe(body: Data(text.utf8), mask: mask)

        XCTAssertEqual(described.entries["body"]?.stringValue?.contains("as"), false)
        XCTAssertTrue(described.isCut)
    }

    func testASecretInsideOneAddedLaterLeavesNoneOfItShowing() {
        let mask = SecretMask(secrets: ["t0ken"]).adding(["t0ken-secret"])

        XCTAssertEqual(mask("t0ken t0ken-secret"), "\(TemplateResolver.mask) \(TemplateResolver.mask)")
    }

    func testASecretIsFoundInTheEncodingsServersUse() {
        let secrets = ["t0ken-secret", "pässword12", "p€ss–word’1", "пароль-секрет"]
        let mask = SecretMask(secrets: Set(secrets))
        for secret in secrets {
            for encoding in [String.Encoding.utf8, .utf16, .utf16LittleEndian, .utf16BigEndian, .windowsCP1252] {
                guard let bytes = "{\"a\":\"\(secret)\"}".data(using: encoding) else {
                    continue
                }
                XCTAssertTrue(mask.finds(in: bytes), "\(secret) in \(encoding)")
                XCTAssertFalse(mask.finds(in: bytes.dropLast(bytes.count / 2)), "Half of \(secret) in \(encoding)")
            }
        }
    }

    func testAKeyIsFoundInItsOwnBytes() {
        // Its base64 holds a `+` and a `/`, which URL-safe base64 writes otherwise.
        let key = Data((0..<32).map { 255 - $0 * 7 }), encoded = key.base64EncodedString()
        for secret in [encoded, encoded.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").filter { $0 != "=" }] {
            let mask = SecretMask(secrets: [secret])

            XCTAssertTrue(mask.finds(in: Data([0xFF]) + key), secret)
            XCTAssertFalse(mask.finds(in: Data([0xFF]) + key.dropLast()), secret)
        }
    }

    func testABinaryBodyIsLeftOutWhenItHoldsASecret() async throws {
        let split = Data(repeating: 0xFF, count: MCPExecutionTools.bodyLimit * 3 / 4 - 4)
        for body in [
            Data([0xFF]) + Data("t0ken-secret".utf8),
            Data([0xFF]) + Data(Data("ann:t0ken-secret".utf8).base64EncodedString().utf8),
            try XCTUnwrap("é t0ken-secret".data(using: .utf16)),
            try XCTUnwrap("t0ken-secret".data(using: .utf16LittleEndian)),
            split + Data("t0ken-secret".utf8)
        ] {
            let response = try await response(body)

            XCTAssertNotNil(response["bodyWithheld"])
            XCTAssertNil(response["bodyBase64"])
            XCTAssertNil(response["body"])
        }
        let image = Data([0x89, 0x50, 0xFF, 0x00])
        let harmless = try await response(image)
        XCTAssertEqual(harmless["bodyBase64"], .string(image.base64EncodedString()))
        XCTAssertEqual(harmless["truncated"], false)
        let withZero = try await response(Data("t0ken-secret\0".utf8))
        XCTAssertEqual(withZero["body"], .string(TemplateResolver.mask + "\0"))
    }

    func testARefusedHandshakesBodyIsTreatedTheSame() {
        for (body, key) in [(Data("t0ken-secret".utf8), "body"), (Data([0xFF]) + Data("t0ken-secret".utf8), "bodyWithheld")] {
            let refusal = HTTPResponseRecord(statusCode: 401, headers: [], body: body, url: "", startedAt: Date(), duration: 0)
            let record = WebSocketRecord(url: "", handshake: refusal, end: .refused(message: ""))

            let described = MCPExecutionTools.webSocket(
                record,
                cachedCut: false,
                mask: SecretMask(secrets: ["t0ken-secret"])
            )

            let handshake = described["handshake"]?.objectValue ?? [:]
            XCTAssertEqual(handshake.keys.filter { $0.hasPrefix("body") }, [key])
            XCTAssertFalse(MCPJSON.text(.object(handshake)).contains("t0ken"))
        }
    }

    /// A run as its history keeps it, with every text cut inside a secret, which was one when the run was recorded or has
    /// been made one since.
    func testTheStartOfASecretSplitByTheHistorysCutIsLeftOut() throws {
        let limit = RunHistoryStore.messageLimit
        let mask = SecretMask(secrets: ["ab-t0ken-secret", "t0ken-other"])
        let text = String(repeating: "x", count: limit - 9) + "ab-t0ken-secret"
        let bytes = Data(repeating: 0xFF, count: limit * 3 / 4 - 9) + Data("ab-t0ken-secret".utf8)
        func webSocket(_ message: WebSocketMessageRecord) -> RequestExchange.Outcome {
            .webSocket(WebSocketRecord(url: "wss://x", entries: [WebSocketEntry(sequence: 0, offset: 0, kind: .message(message))]))
        }
        let key = RunKey(RequestNodeID(), in: ProjectID())
        let blank = HistoryFixtures.exchange(key, statusCode: 200, at: 1)
        var streaming = try XCTUnwrap(blank.response)
        streaming.eventStream = EventStreamRecord(
            entries: [EventStreamEntry(sequence: 0, offset: 0, kind: .event(ServerSentEvent(type: text, id: text, data: text)))],
            lastEventID: text,
            end: .failed(message: text)
        )
        let call = GRPCCallRecord(target: "x", method: "a.B/C", kind: .unary, events: [
            GRPCMessageEvent(direction: .received, offset: 0, json: text, byteCount: 0)
        ])
        let store = RunHistoryStore(directory: fixture.storage.directory.file("Cut"))
        let outcomes: [RequestExchange.Outcome] = [
            .response(streaming), .grpc(call),
            webSocket(WebSocketMessageRecord(direction: .received, format: .text, text: text)),
            webSocket(WebSocketMessageRecord(direction: .received, format: .binary, text: bytes.base64EncodedString()))
        ]

        for (index, outcome) in outcomes.enumerated() {
            var exchange = blank
            exchange.id = RunID()
            exchange.outcome = outcome
            exchange.request = ResolvedHTTPRequest(
                method: "POST", url: "x", headers: [], bodyPreview: text.prefix(utf8Count: limit), bodyByteCount: text.utf8.count
            )
            store.insert(exchange, secrets: ["ab-t0ken-secret"])
            let stored = try XCTUnwrap(store.load(exchange.id, for: key.requestID, in: key.projectID))
            let described = MCPJSON.text(.object(MCPExecutionTools.describe(stored, mask: mask)))

            XCTAssertFalse(described.contains("ab-"), "\(index)")
            XCTAssertFalse(described.contains(Data("ab-t0ken-".utf8).base64EncodedString()), "\(index)")
            XCTAssertEqual(described.contains("withheld"), index == 3)
            XCTAssertTrue(described.contains("xxx\(TemplateResolver.mask)\""), "\(index)")
            XCTAssertTrue(stored.isCovered(by: mask), "\(index)")
            XCTAssertFalse(stored.isCovered(by: SecretMask(secrets: [])), "\(index)")
        }
    }

    /// The cut keeps a character whole, so it can fall up to three bytes short of the limit.
    func testATextUpToThreeBytesShortOfTheHistorysLimitMayEndInASecretsStart() {
        let mask = SecretMask(secrets: ["t0ken-secret"])
        for short in 0...4 {
            let start = String(repeating: "x", count: RunHistoryStore.messageLimit - short - 5)

            XCTAssertEqual(mask(start + "t0ken"), start + (short < 4 ? TemplateResolver.mask : "t0ken"), "\(short) short")
        }
        let start = String(repeating: "x", count: RunHistoryStore.messageLimit - 17)
        XCTAssertEqual(mask(start + "t0ken-secrett0ken"), start + TemplateResolver.mask)
    }

    func testTheStartOfASecretIsFoundWhereBytesWereCut() {
        let key = Data((0..<32).map { 255 - $0 * 7 })
        for (secret, bytes) in [(key.base64EncodedString(), key), ("pässword12", Data("pässword12".utf8))] {
            let mask = SecretMask(secrets: [secret])
            for count in [3, bytes.count - 1] {
                let cut = Data([0xFF]) + bytes.prefix(count)

                XCTAssertTrue(mask.finds(in: cut, areCut: true), "\(count) bytes of \(secret)")
                XCTAssertFalse(mask.finds(in: cut), "\(count) bytes of \(secret)")
            }
            XCTAssertFalse(mask.finds(in: Data([0xFF]) + bytes.prefix(2), areCut: true), secret)
        }
    }
}
