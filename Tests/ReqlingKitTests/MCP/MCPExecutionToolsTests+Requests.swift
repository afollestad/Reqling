import MCP
@testable import ReqlingKit
import XCTest

/// Requests as agents see them, resolved or sent, with every secret the project stores masked, not only those the run saw.
@MainActor
extension MCPExecutionToolsTests {
    func testAPastRequestMasksAVariableMadeSecretSince() async throws {
        let target: [String: Value] = ["project": .string(project.description), "request": .string(request)]
        _ = try await fixture.success("create_variables", [
            "project": .string(project.description), "variables": [["key": "session", "value": "s3ssion-value"]]
        ])
        let executed = try await execute(["overrides": [
            "method": "POST",
            "url": "{{baseUrl}}/{{session}}",
            "headers": [["key": "X-Session", "value": "{{session}}"]],
            "body": ["mode": "raw", "raw": ["text": "in {{session}}"]]
        ]])

        _ = try await fixture.success("update_variables", ["project": .string(project.description), "variables": [
            ["key": "session", "secret": true]
        ]])
        let last = try await fixture.success("get_last_response", target)
        let past = try await fixture.success("get_run", target.merging(["run": try XCTUnwrap(executed["run"])]) { $1 })

        XCTAssertEqual(executed["request"]?["bodyPreview"], "in s3ssion-value")
        for run in [last, past] {
            XCTAssertFalse(MCPJSON.text(.object(run)).contains("s3ssion-value"), MCPJSON.text(.object(run)))
            XCTAssertEqual(run["request"]?["url"], .string("\(server.baseURL)/••••••"))
            XCTAssertEqual(run["request"]?["bodyPreview"], "in ••••••")
        }
    }

    func testAPastRunsTemplateMasksACredentialMadeASecretSince() async throws {
        let target: [String: Value] = ["project": .string(project.description), "request": .string(request)]
        _ = try await fixture.success("update_request", target.merging(["spec": [
            "headers": [["key": "X-Key", "value": "typed-s3cret"]], "auth": ["type": "bearer", "token": "typed-s3cret"]
        ]]) { $1 })
        let executed = try await execute()
        _ = try await fixture.success("create_variables", ["project": .string(project.description), "variables": [
            ["key": "key", "value": "typed-s3cret", "secret": true]
        ]])

        let past = try await fixture.success("get_run", target.merging(["run": try XCTUnwrap(executed["run"])]) { $1 })
        let spec = past["spec"]?["http"]

        XCTAssertFalse(MCPJSON.text(.object(past)).contains("typed-s3cret"), MCPJSON.text(.object(past)))
        XCTAssertEqual(spec?["headers"]?.arrayValue?.first?["value"], "••••••")
        XCTAssertEqual(spec?["auth"]?["token"], "••••••")
        XCTAssertEqual(spec?["headers"]?.arrayValue?.first?["key"], "X-Key")
    }

    func testAResolvedRequestMasksASecretTurnedOff() async throws {
        let target: [String: Value] = ["project": .string(project.description)]
        _ = try await fixture.success("create_variables", target.merging(["variables": [
            ["key": "old", "value": "0ld-secret", "secret": true, "enabled": false]
        ]]) { $1 })
        let specs: [(kind: String, spec: Value)] = [
            ("http", ["url": "https://api.test/0ld-secret"]),
            ("grpc", [
                "target": "0ld-secret.test:443",
                "methodPath": "a.B/C",
                "metadata": [["key": "x-old", "value": "0ld-secret"]],
                "messages": [#"{"old":"0ld-secret"}"#]
            ]),
            ("websocket", ["url": "wss://api.test/0ld-secret", "messages": [["text": "0ld-secret"]]])
        ]

        for (kind, spec) in specs {
            let created = try await fixture.success("create_request", target.merging(["name": .string(kind), kind: spec]) { $1 })
            let request = try XCTUnwrap(created["request"]?["id"])
            let resolved = MCPJSON.text(.object(try await fixture.success("resolve_request", target.merging(["request": request]) { $1 })))

            XCTAssertFalse(resolved.contains("0ld-secret"), resolved)
            XCTAssertTrue(resolved.contains("••••••"), resolved)
        }
    }
}
