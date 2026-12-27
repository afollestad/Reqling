import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

extension RequestRunnerTests {
    func testRunsResolveCurrentValuesAndMaskSecretOnes() async throws {
        let server = try await echoServer()
        let fixtureProject = try makeProject(base: server.baseURL)
        fixture.library.currentValues.apply(
            ["path": .value(TemplateVariable(value: "current-secret", isSecret: true))],
            in: .environment(fixtureProject.id, fixtureProject.staging)
        )
        workspace.updateProject(fixtureProject.id) { $0.activeEnvironmentID = fixtureProject.staging }
        let runner = makeRunner()

        let exchange = await runner.run(fixtureProject.request, in: fixtureProject.id)
        let masked = runner.maskingSecrets(in: fixtureProject.id)("echo: current-secret")

        XCTAssertEqual(body(exchange), "GET /current-secret -")
        XCTAssertEqual(exchange.request?.url.contains("current-secret"), false, "The stored request shows it masked")
        XCTAssertEqual(masked, "echo: \(TemplateResolver.mask)")
    }

    func testAMarkerHidesTheSavedValueSoTheRunFallsBackToDefault() async throws {
        let server = try await echoServer()
        let fixtureProject = try makeProject(base: server.baseURL)
        fixture.library.currentValues.apply(["path": .unset], in: .environment(fixtureProject.id, fixtureProject.staging))
        workspace.updateProject(fixtureProject.id) { $0.activeEnvironmentID = fixtureProject.staging }

        let exchange = await makeRunner().run(fixtureProject.request, in: fixtureProject.id)

        XCTAssertEqual(body(exchange), "GET /default -")
    }

    /// Turned off, behind another value, or both, and as the run that sent it resolved it.
    func testMaskingCoversSecretsARunNoLongerSees() throws {
        let project = try makeProject(base: "http://127.0.0.1")
        try fixture.library.mutateGlobalEnvironment {
            $0.variables = [Variable(key: "token", value: "global-secret", isSecret: true), Variable(key: "user", value: "ada")]
        }
        try fixture.library.mutate(project.id) { document in
            document.defaultEnvironment.variables = [
                Variable(key: "token", value: "saved-secret", isSecret: true),
                Variable(key: "login", value: "{{user}}/{{token}}", isEnabled: false, isSecret: true)
            ]
            document.updateEnvironment(project.staging) {
                $0.variables = [
                    Variable(key: "key", value: "disabled-secret", isEnabled: false, isSecret: true),
                    Variable(key: "user", value: "bob"),
                    Variable(key: "stagingLogin", value: "{{user}}/staging", isSecret: true)
                ]
            }
        }
        fixture.library.currentValues.apply(
            ["token": .value(TemplateVariable(value: "current-secret", isSecret: true))],
            in: .environment(project.id, fixture.library.document(project.id)?.defaultEnvironment.id ?? project.staging)
        )

        let mask = makeRunner().maskingSecrets(in: project.id, variableOverrides: ["token": "one-run"])

        for secret in ["global-secret", "saved-secret", "current-secret", "disabled-secret", "ada/one-run", "bob/one-run", "bob/staging"] {
            XCTAssertEqual(mask("<\(secret)>"), "<\(TemplateResolver.mask)>", secret)
        }
        for text in ["ada", "ada/staging"] {
            XCTAssertEqual(mask(text), text)
        }
    }
}
