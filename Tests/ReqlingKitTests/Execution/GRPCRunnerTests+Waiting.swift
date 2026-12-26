import Foundation
import GRPCReflectionService
@testable import ReqlingKit
import ReqlingTemplating
import SwiftProtobuf
import XCTest

/// What opening a request asks its server by itself, in a project nothing was sent from on this Mac.
@MainActor
extension GRPCRunnerTests {
    func testReflectionWaitsOnlyForARequestThatUsesPersonalVariablesOrScripts() async throws {
        let server = try await start()
        let original = echoSpec("Unary", schema: .reflection)
        let (project, request) = try makeProject(original, server: server, variables: [
            Variable(key: "token", value: "s3cret", isSecret: true),
            Variable(key: "nested", value: "Bearer {{token}}")
        ])
        try fixture.library.mutateGlobalEnvironment { $0.variables = [Variable(key: "host", value: "127.0.0.1:1")] }
        let runner = makeRunner()
        func waits(_ change: (inout GRPCRequestSpec) -> Void) throws -> Bool {
            var spec = original
            change(&spec)
            try fixture.library.mutate(project) { try $0.updateRequest(request) { $0.kind = .grpc(spec) } }
            return runner.reflectionWaits(for: request, in: project)
        }

        XCTAssertFalse(try waits { _ in }, "The project's own variables")
        XCTAssertFalse(try waits { $0.metadata = [KeyValuePair(key: "x-token", value: "{{token}}", isEnabled: false)] })
        XCTAssertFalse(try waits { $0.messages = [#"{"text": "{{token}}"}"#] }, "Reflection sends no message")
        XCTAssertFalse(try waits { $0.target = "" })
        XCTAssertTrue(try waits { $0.auth = .bearer(token: "{{token}}") })
        XCTAssertTrue(try waits { $0.metadata = [KeyValuePair(key: "authorization", value: "{{nested}}")] })
        XCTAssertTrue(try waits { $0.target = "{{host}}" }, "No target without the variable")
        XCTAssertTrue(try waits { spec in
            spec.auth = .bearer(token: "{{token}}")
            spec.schema = .automatic
        }, "Automatic asks the server of a project without protos")
        XCTAssertFalse(try waits { spec in
            spec.auth = .bearer(token: "{{token}}")
            spec.schema = .descriptorSet(.relative("codec_test.binpb"))
        })

        XCTAssertFalse(try waits { _ in })
        try fixture.library.mutate(project) { document in
            try document.updateRequest(request) { $0.scripts.preRequest = "rq.cookies.get('session')" }
        }
        XCTAssertFalse(runner.reflectionWaits(for: request, in: project), "An untrusted project's scripts don't run")
        workspace.updateProject(project) { $0.scriptTrust = .trusted }
        XCTAssertTrue(runner.reflectionWaits(for: request, in: project))
        XCTAssertFalse(try waits { $0.target = "not a target" }, "Nothing to ask")

        workspace.updateProject(project) { $0.scriptTrust = .declined }
        XCTAssertFalse(try waits { _ in })
        try fixture.library.mutate(project) { $0.auth = .bearer(token: "{{token}}") }
        XCTAssertTrue(try waits { _ in }, "An auth it inherits")
    }

    func testReflectionWaitsUntilTheServerWasAskedOrSentTo() async throws {
        let server = try await start([try ReflectionService(descriptorSetFileURLs: [try ProtocFixtures.codecDescriptorSet])])
        var spec = echoSpec("Unary", schema: .reflection)
        spec.metadata = [KeyValuePair(key: "x-token", value: "{{token}}")]
        let secret = [Variable(key: "token", value: "s3cret", isSecret: true)]
        let (asked, askedRequest) = try makeProject(spec, server: server, variables: secret)
        let (sent, sentRequest) = try makeProject(spec, server: server, variables: secret)
        let runner = makeRunner()
        XCTAssertTrue(runner.reflectionWaits(for: askedRequest, in: asked))

        _ = try await runner.grpcSchema(for: askedRequest, in: asked)
        XCTAssertFalse(runner.reflectionWaits(for: askedRequest, in: asked), "Its schema is at hand")

        XCTAssertTrue(runner.reflectionWaits(for: sentRequest, in: sent))
        let exchange = await runner.run(sentRequest, in: sent)
        XCTAssertNil(exchange.failure)
        runner.grpcSchemas?.refreshReflection(in: sent)
        XCTAssertFalse(runner.reflectionWaits(for: sentRequest, in: sent))
    }

    func testASchemaReadWhereAScriptPointsTheRequestIsAtHandWithoutTheScript() async throws {
        let server = try await start([try ReflectionService(descriptorSetFileURLs: [try ProtocFixtures.codecDescriptorSet])])
        let (project, request) = try makeProject(echoSpec("Unary", schema: .reflection), server: server)
        try fixture.library.mutate(project) { document in
            document.defaultEnvironment.variables = [Variable(key: "target", value: "127.0.0.1:1")]
            try document.updateRequest(request) { $0.scripts.preRequest = "rq.variables.set('target', '\(server.target)')" }
        }
        workspace.updateProject(project) { $0.scriptTrust = .trusted }
        let scripts = ScriptFixtures.countingRunner()
        let runner = makeRunner(scripts: scripts)
        XCTAssertTrue(runner.reflectionWaits(for: request, in: project))

        for reads in 1...2 {
            runner.grpcSchemas?.refreshReflection(in: project)
            _ = try await runner.grpcSchema(for: request, in: project)
            XCTAssertFalse(runner.reflectionWaits(for: request, in: project))
            _ = try await runner.grpcSchema(for: request, in: project)
            XCTAssertEqual(scripts.launches, reads)
        }

        runner.grpcSchemas?.refreshReflection(in: project)
        let exchange = await runner.run(request, in: project)
        XCTAssertNil(exchange.failure)
        let launches = scripts.launches
        _ = try await runner.grpcSchema(for: request, in: project)
        _ = try await runner.grpcSchema(for: request, in: project)
        XCTAssertEqual(scripts.launches, launches + 1, "What a send read is found under the scripts' target first")
    }

    func testASchemaReadWhereAScriptPointsTheRequestIsItsOwn() async throws {
        let server = try await start([try ReflectionService(descriptorSetFileURLs: [try ProtocFixtures.codecDescriptorSet])])
        var other = Google_Protobuf_FileDescriptorProto()
        other.name = "other.proto"
        other.service = [.with { $0.name = "Other" }]
        let otherServer = try await start([AlphaReflectionService(files: [other])])
        let (project, plain) = try makeProject(echoSpec("Unary", schema: .reflection), server: server)
        func scripted(to target: GRPCTestServer) throws -> RequestNodeID {
            var item = RequestItem(name: "Scripted", kind: .grpc(echoSpec("Unary", schema: .reflection)))
            item.scripts.preRequest = "rq.variables.set('target', '\(target.target)')"
            try fixture.library.mutate(project) { try $0.insert(.request(item), into: nil) }
            return item.id
        }
        let elsewhere = try scripted(to: otherServer)
        let back = try scripted(to: server)
        workspace.updateProject(project) { $0.scriptTrust = .trusted }
        let runner = makeRunner()
        func services(_ request: RequestNodeID) async throws -> [String] {
            try await runner.grpcSchema(for: request, in: project).registry.services.map(\.fullName)
        }

        for _ in 1...2 {
            let found = try await services(elsewhere)
            XCTAssertEqual(found, ["Other"])
        }
        let found = try await services(back)
        XCTAssertEqual(found, [EchoService.name], "Another script's target")
        let exchange = await runner.run(plain, in: project)
        XCTAssertNil(exchange.failure, "A send that connects where the script-free target says")
        let again = try await services(elsewhere)
        XCTAssertEqual(again, ["Other"], "Still its own")

        try fixture.library.mutate(project) { try $0.updateRequest(elsewhere) { $0.scripts.preRequest = "" } }
        let unscripted = await runner.run(elsewhere, in: project)
        XCTAssertNil(unscripted.failure, "A send never uses what a script led to")
        let own = try await services(elsewhere)
        XCTAssertEqual(own, [EchoService.name], "Nothing leads it there now")
    }
}
