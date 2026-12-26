import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// What opening a request sends by itself, in a project nothing was sent from on this Mac.
@MainActor
extension GraphQLSchemaServiceTests {
    func testIntrospectionWaitsOnlyForARequestThatUsesPersonalVariablesOrScripts() throws {
        let setup = try makeProject(base: "https://api.test/graphql")
        try fixture.library.mutateGlobalEnvironment {
            $0.variables = [("team", "core"), ("server", "https://api.test"), ("port", "8443")].map { Variable(key: $0.0, value: $0.1) }
        }
        try fixture.library.mutate(setup.project) { document in
            document.defaultEnvironment.variables.append(Variable(key: "nested", value: "Bearer {{token}}"))
        }
        let runner = makeRunner()
        let original = try XCTUnwrap(fixture.library.document(setup.project)?.request(setup.request)?.kind.httpSpec)
        func waits(_ change: (inout HTTPRequestSpec) -> Void) throws -> Bool {
            var spec = original
            change(&spec)
            try fixture.library.mutate(setup.project) { try $0.updateRequest(setup.request) { $0.kind = .http(spec) } }
            return runner.introspectionWaits(for: setup.request, in: setup.project)
        }

        XCTAssertFalse(try waits { _ in }, "The project's own variables")
        XCTAssertFalse(try waits { $0.headers = [KeyValuePair(key: "X-Token", value: "{{token}}", isEnabled: false)] })
        XCTAssertFalse(try waits { $0.body.graphQL.query = "{{token}}" }, "Introspection sends its own query")
        XCTAssertFalse(try waits { $0.url = "not a url" })
        XCTAssertTrue(try waits { $0.auth = .basic(username: "me", password: "{{token}}") })
        XCTAssertTrue(try waits { $0.headers = [KeyValuePair(key: "Authorization", value: "{{nested}}")] })
        XCTAssertTrue(try waits { $0.queryParameters = [KeyValuePair(key: "team", value: "{{team}}")] })
        XCTAssertTrue(try waits { $0.url = "{{server}}/graphql" })
        XCTAssertTrue(try waits { $0.url = "https://api.test:{{port}}/graphql" }, "No URL without the variable")
        XCTAssertFalse(try waits { $0.url = "https://api.test:{{missing}}/graphql" }, "No URL either way")
        XCTAssertFalse(try waits { $0.auth = .bearer(token: "{{session}}") })
        let environment = try XCTUnwrap(fixture.library.document(setup.project)).defaultEnvironment.id
        fixture.library.currentValues.apply(["session": .value(TemplateVariable(value: "abc"))], in: .environment(setup.project, environment))
        XCTAssertTrue(try waits { $0.auth = .bearer(token: "{{session}}") }, "A script set it on this Mac")
        XCTAssertFalse(try waits { spec in
            spec.auth = .bearer(token: "{{token}}")
            spec.body.graphQL.schema = .file(.relative("api.graphql"))
        })

        XCTAssertFalse(try waits { _ in })
        try fixture.library.mutate(setup.project) { document in
            try document.updateRequest(setup.request) { $0.scripts.preRequest = "rq.cookies.get('session')" }
        }
        XCTAssertFalse(runner.introspectionWaits(for: setup.request, in: setup.project), "An untrusted project's scripts don't run")
        workspace.updateProject(setup.project) { $0.scriptTrust = .trusted }
        XCTAssertTrue(runner.introspectionWaits(for: setup.request, in: setup.project))
    }

    func testIntrospectionWaitsUntilSomethingIsSentFromTheProject() async throws {
        let server = try await start()
        let setup = try makeProject(base: server.url.absoluteString, folderAuth: .bearer(token: "{{token}}"))
        let runner = makeRunner()
        func setVariables(_ text: String) throws {
            try fixture.library.mutate(setup.project) { document in
                try document.updateRequest(setup.request) { item in
                    guard case .http(var spec) = item.kind else {
                        return
                    }
                    spec.body.graphQL.variables = text
                    item.kind = .http(spec)
                }
            }
        }
        try setVariables(#"{"id": "{{missing}}"}"#)

        let refused = await runner.run(setup.request, in: setup.project)
        XCTAssertNil(refused.request)
        XCTAssertTrue(runner.introspectionWaits(for: setup.request, in: setup.project), "A refused run sends nothing")
        try setVariables("")
        _ = await runner.run(setup.request, in: setup.project)

        XCTAssertFalse(runner.introspectionWaits(for: setup.request, in: setup.project))
        XCTAssertTrue(WorkspaceStateStore(fileURL: workspaceFile).projectState(setup.project).hasSentRequests)
    }

    func testRunsCountAsSentOnlyFromBeforeSendsWereNoted() async throws {
        let setup = try makeProject(base: "http://127.0.0.1:1/graphql", folderAuth: .bearer(token: "{{token}}"))
        let other = try makeProject(base: "http://127.0.0.1:1/graphql", folderAuth: .bearer(token: "{{token}}"))
        let runner = makeRunner()
        _ = await runner.run(setup.request, in: setup.project)
        runner.flushHistory()
        workspace.updateProject(setup.project) { $0.hasSentRequests = false }

        XCTAssertTrue(makeRunner().introspectionWaits(for: setup.request, in: setup.project), "As runs a moved request brought along")

        var stored = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: workspaceFile)) as? [String: Any])
        XCTAssertNotNil(stored.removeValue(forKey: "notesSends"))
        try JSONSerialization.data(withJSONObject: stored).write(to: workspaceFile)
        workspace = WorkspaceStateStore(fileURL: workspaceFile)
        let updated = makeRunner()

        XCTAssertFalse(updated.introspectionWaits(for: setup.request, in: setup.project))
        XCTAssertTrue(updated.introspectionWaits(for: other.request, in: other.project))
        XCTAssertTrue(WorkspaceStateStore(fileURL: workspaceFile).state.notesSends)
    }

    private var workspaceFile: URL {
        fixture.directory.file("Support/workspace.json")
    }
}
