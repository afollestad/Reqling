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
}
