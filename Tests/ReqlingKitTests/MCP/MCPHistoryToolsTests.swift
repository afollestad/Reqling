import Foundation
import MCP
@testable import ReqlingKit
import XCTest

/// Runs recorded through `execute_request` against a loopback server that echoes the `Authorization` it received, so
/// a test sees that a stored run is masked like a live one.
@MainActor
final class MCPHistoryToolsTests: XCTestCase {
    private var fixture: MCPFixture!
    private var server: TestHTTPServer!
    private var project: ProjectID!
    private var request: String!

    override func setUp() async throws {
        fixture = try MCPFixture()
        server = try await TestHTTPServer.start { request in
            .text("\(request.uri) auth=\(request.header("Authorization") ?? "-")")
        }
        project = try await fixture.makeProject()
        _ = try await fixture.success("create_variables", ["project": .string(project.description), "variables": [
            ["key": "baseUrl", "value": .string(server.baseURL)],
            ["key": "token", "value": "t0ken-secret", "secret": true]
        ]])
        let created = try await fixture.success("create_request", [
            "project": .string(project.description),
            "name": "Echo",
            "http": ["url": "{{baseUrl}}/echo", "auth": ["type": "bearer", "token": "{{token}}"]]
        ])
        request = try XCTUnwrap(created["request"]?["id"]?.stringValue)
    }

    override func tearDown() async throws {
        try await server.shutdown()
        fixture.cleanUp()
    }

    func testAResponseReqlingStoppedReadingSaysSo() async throws {
        let requestID = try XCTUnwrap(RequestNodeID(string: request))
        for isCutOff in [nil, true] {
            fixture.runner.forget(requestID, in: project)
            RunHistoryStore(directory: fixture.storage.directory.file("Support/History")).save(RequestExchange(
                projectID: project,
                requestID: requestID,
                startedAt: Date(timeIntervalSince1970: isCutOff == nil ? 1 : 2),
                environmentName: nil,
                request: nil,
                outcome: .response(HTTPResponseRecord(
                    statusCode: 200, headers: [], body: Data(), url: server.baseURL, startedAt: .distantPast, duration: 1, isCutOff: isCutOff
                ))
            ))

            let last = try await fixture.success("get_last_response", ["project": .string(project.description), "request": .string(request)])

            let note = last["response"]?["bodyCutOff"]?.stringValue
            XCTAssertEqual(note, isCutOff == nil ? nil : "The response went on past 1 GB, where Reqling stopped reading it.")
        }
    }

    func testRunsListNewestFirstAndReadBackMaskedWithTheirTemplate() async throws {
        let first = try await execute()
        let second = try await execute(["overrides": ["url": "{{baseUrl}}/again"]])

        let listed = try await fixture.success("list_runs", ["project": .string(project.description), "request": .string(request)])
        let runs = try XCTUnwrap(listed["runs"]?.arrayValue)
        XCTAssertEqual(runs.compactMap { $0["run"]?.stringValue }, [second["run"], first["run"]].compactMap { $0?.stringValue })
        XCTAssertEqual(runs.first?["status"], 200)
        XCTAssertEqual(runs.first?["outcome"], "succeeded")
        XCTAssertEqual(listed["total"], 2)

        let older = try await fixture.success("get_run", [
            "project": .string(project.description), "request": .string(request), "run": try XCTUnwrap(first["run"])
        ])
        let body = try XCTUnwrap(older["response"]?["body"]?.stringValue)
        XCTAssertTrue(body.hasPrefix("/echo "), body)
        XCTAssertFalse(body.contains("t0ken-secret"), "a stored run is masked like a live one: \(body)")
        XCTAssertEqual(older["spec"]?["http"]?["url"], "{{baseUrl}}/echo")
        XCTAssertEqual(older["spec"]?["http"]?["auth"]?["token"], "{{token}}", "the template, never its resolved value")
    }

    func testASecretChangedOrDeletedSinceStaysMaskedAndIsWithheldOnceForgotten() async throws {
        let run = try await executedRun()
        let plain = try await executedRun(["overrides": ["auth": ["type": "none"]]])
        try await assertWithheldOnceForgotten(false, run, in: project)

        _ = try await fixture.success("update_variables", ["project": .string(project.description), "variables": [
            ["key": "token", "value": "r0tated"]
        ]])
        try await assertWithheldOnceForgotten(true, run, in: project)
        try await assertWithheldOnceForgotten(false, plain, in: project)

        _ = try await fixture.success("delete_variables", ["project": .string(project.description), "keys": ["token"]])
        try await assertWithheldOnceForgotten(true, run, in: project)
        try await assertWithheldOnceForgotten(false, plain, in: project)
    }

    func testARequestsRunsKeepTheSecretsOfTheProjectItLeft() async throws {
        let run = try await executedRun()
        let destination = try await fixture.makeProject("Other")

        _ = try await fixture.success("move_request", [
            "project": .string(project.description), "request": .string(request), "destinationProject": .string(destination.description)
        ])

        try await assertWithheldOnceForgotten(true, run, in: destination)
    }

    func testARunWithScriptsKeepsTheSecretsTheyDontSee() async throws {
        let target: [String: Value] = ["project": .string(project.description)]
        _ = try await fixture.success("create_variables", target.merging(["variables": [
            ["key": "old", "value": "0ld-secret", "secret": true, "enabled": false]
        ]]) { $1 })
        _ = try await fixture.success("update_request", target.merging([
            "request": .string(request), "scripts": ["preRequest": #"rq.variables.set("made", "run-l0cal", { secret: true })"#]
        ]) { $1 })
        let run = try await executedRun(["overrides": ["url": "{{baseUrl}}/0ld-secret/run-l0cal"]])

        _ = try await fixture.success("delete_variables", target.merging(["keys": ["old"]]) { $1 })
        let past = try await fixture.success("get_run", target.merging([
            "request": .string(request), "run": .string(run.description)
        ]) { $1 })

        XCTAssertEqual(past["response"]?["url"]?.stringValue, "\(server.baseURL)/••••••/••••••")
    }

    func testASecretStoredSinceThatHoldsOneTheRunHadIsMaskedWhole() async throws {
        let target: [String: Value] = ["project": .string(project.description), "request": .string(request)]
        let run = try await executedRun(["overrides": ["url": "{{baseUrl}}/t0ken-secret.k3y-tail"]])

        _ = try await fixture.success("create_variables", ["project": .string(project.description), "variables": [
            ["key": "issued", "value": "t0ken-secret.k3y-tail", "secret": true]
        ]])
        let last = try await fixture.success("get_last_response", target)
        let past = try await fixture.success("get_run", target.merging(["run": .string(run.description)]) { $1 })

        for described in [last, past] {
            XCTAssertEqual(described["response"]?["url"]?.stringValue, "\(server.baseURL)/••••••")
            XCTAssertEqual(described["response"]?["body"]?.stringValue, "/•••••• auth=Bearer ••••••")
        }
    }

    /// The history alone keeps digests, so a run still in memory must keep its secrets, as must one not over yet.
    func testManyLaterRunsDontUnmaskAResponseStillInMemory() async throws {
        let run = try await executedRun()
        let live = RunStamp(id: RunID(), startedAt: .distantPast, spec: nil, environment: nil)
        fixture.runner.liveStamps[RunKey(RequestNodeID(), in: project)] = live
        fixture.runner.runSecrets.remember(["live"], for: live.id)
        let later = (0..<RunSecretMemory.capacity).map { _ in RunID() }
        later.forEach { fixture.runner.runSecrets.remember(["later"], for: $0) }
        let other = try await fixture.success("create_request", [
            "project": .string(project.description), "name": "Other", "http": ["url": "{{baseUrl}}/other"]
        ])

        _ = try await fixture.success("execute_request", [
            "project": .string(project.description), "request": try XCTUnwrap(other["request"]?["id"])
        ])

        XCTAssertEqual(fixture.runner.runSecrets.secrets(of: run)?.contains("t0ken-secret"), true)
        XCTAssertEqual(fixture.runner.runSecrets.secrets(of: live.id), ["live"])
        XCTAssertEqual(later.prefix(4).map { fixture.runner.runSecrets.secrets(of: $0) }, [nil, nil, nil, ["later"]])
    }

    func testAWithheldRunsFailureKeepsOnlyItsKind() async throws {
        _ = try await fixture.success("update_request", [
            "project": .string(project.description), "request": .string(request),
            "scripts": ["preRequest": #"throw new Error(btoa("user:" + rq.variables.get("token")))"#]
        ])
        let run = try await executedRun()
        let known = try await describedAfterRelaunch(run, in: project)

        _ = try await fixture.success("delete_variables", ["project": .string(project.description), "keys": ["token"]])
        let forgotten = try await describedAfterRelaunch(run, in: project)

        XCTAssertNotNil(known["failure"]?["message"])
        XCTAssertEqual(forgotten["failure"], ["kind": "script"])
        XCTAssertNotNil(forgotten["withheld"])
    }

    /// Reads `run` now, then as after a relaunch, when only its history can tell whether it holds a secret nothing keeps.
    private func assertWithheldOnceForgotten(
        _ isWithheld: Bool,
        _ run: RunID,
        in project: ProjectID,
        line: UInt = #line
    ) async throws {
        let arguments: [String: Value] = ["project": .string(project.description), "request": .string(request), "run": .string(run.description)]
        let past = try await fixture.success("get_run", arguments, line: line)
        let later = try await describedAfterRelaunch(run, in: project, line: line)

        XCTAssertFalse(MCPJSON.text(.object(past)).contains("t0ken-secret"), line: line)
        XCTAssertFalse(MCPJSON.text(.object(later)).contains("t0ken-secret"), line: line)
        XCTAssertNotNil(past["response"]?["body"], line: line)
        XCTAssertEqual(later["response"]?["body"] == nil, isWithheld, line: line)
        XCTAssertEqual(later["withheld"] != nil, isWithheld, line: line)
    }

    private func describedAfterRelaunch(_ run: RunID, in project: ProjectID, line: UInt = #line) async throws -> [String: Value] {
        let relaunched = fixture.relaunchedRunner()
        let stored = await relaunched.history.exchange(run, for: try XCTUnwrap(RequestNodeID(string: request)), in: project)
        return MCPExecutionTools.describeRecorded(
            try XCTUnwrap(stored, line: line),
            mask: relaunched.maskingSecrets(in: project),
            runner: relaunched
        )
    }

    func testClearingARequestOrAProjectEmptiesItsHistory() async throws {
        _ = try await execute()

        _ = try await fixture.success("clear_history", ["project": .string(project.description), "request": .string(request)])
        let afterRequest = try await fixture.success("list_runs", ["project": .string(project.description), "request": .string(request)])
        XCTAssertEqual(afterRequest["total"], 0)

        _ = try await execute()
        _ = try await fixture.success("clear_history", ["project": .string(project.description)])
        let last = try await fixture.success("get_last_response", ["project": .string(project.description), "request": .string(request)])
        XCTAssertEqual(last["ran"], false)
    }

    func testAnUnknownRunIsRefused() async {
        let missing = await fixture.failure("get_run", [
            "project": .string(project.description), "request": .string(request), "run": .string(RunID().description)
        ])
        let malformed = await fixture.failure("get_run", ["project": .string(project.description), "request": .string(request), "run": "latest"])

        XCTAssertTrue(missing.contains("has no run"), missing)
        XCTAssertTrue(malformed.contains("run's ID"), malformed)
    }

    func testHistorySettingsReadAndChange() async throws {
        let changed = try await fixture.success("update_settings", ["historyRetention": "week", "historySizeLimit": "1GB"])
        let refused = await fixture.failure("update_settings", ["historyRetention": "fortnight"])

        XCTAssertEqual(changed["historyRetention"], "week")
        XCTAssertEqual(changed["historySizeLimit"], "1GB")
        XCTAssertEqual(fixture.settings.settings.historyRetention, .week)
        XCTAssertTrue(refused.contains("day, week, month, quarter, forever"), refused)
    }

    private func executedRun(_ extra: [String: Value] = [:]) async throws -> RunID {
        let executed = try await execute(extra)
        return try XCTUnwrap(executed["run"]?.stringValue.flatMap(RunID.init(string:)))
    }

    private func execute(_ extra: [String: Value] = [:]) async throws -> [String: Value] {
        try await fixture.success("execute_request", ["project": .string(project.description), "request": .string(request)].merging(extra) { $1 })
    }
}
