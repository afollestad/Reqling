import Foundation
import ReqlingKit
import XCTest

/// Entries in a project's folder that aren't Reqling's: left as they are, and never read as the project's own.
@MainActor
extension ProjectLibraryTests {
    /// A script's configuration beside the requests, a protocol's settings, and an environment as Postman exports it.
    func testAnotherToolsJSONIsReportedAndNeverAdopted() throws {
        let id = try fixture.library.createProject(named: "Foreign")
        let foreign = [
            "requests/package.json": #"{"name": "tools", "version": "1.0.0"}"#,
            "requests/client.json": #"{"name": "client", "grpc": {"deadline": 5}}"#,
            "environments/staging.json": #"{"id": "\(UUID().uuidString)", "name": "Staging", "values": [{"key": "host", "value": "a"}]}"#
        ]
        for (path, contents) in foreign {
            try fixture.write(contents, to: path, in: id)
        }

        fixture.library.reload(id)
        try fixture.library.mutate(id) { document in
            document.name = "Saved"
            document.environments = [RequestEnvironment(name: "Staging")]
            try document.insert(.request(.http("Package")), into: nil)
        }

        let project = try XCTUnwrap(fixture.library.project(id))
        XCTAssertEqual(project.document?.items.map(\.name), ["Package"])
        XCTAssertEqual(Set(project.issues.map(\.path)), Set(foreign.keys))
        XCTAssertEqual(project.issues.filter(\.losesContent).map(\.path), ["environments/staging.json"], "A request's folder never listed it")
        for (path, contents) in foreign {
            XCTAssertEqual(try fixture.contents(path, in: id), contents)
        }
        XCTAssertTrue(fixture.exists("requests/package-2.json", in: id))
        XCTAssertTrue(fixture.exists("environments/staging-2.json", in: id))
    }

    func testAnotherToolsFileNamedLikeAFolderNeverCountsAsTheProjects() throws {
        let id = try fixture.library.createProject(named: "Foreign")
        try fixture.library.mutate(id) { $0.items = [.folder(RequestFolder(name: "Users"))] }
        try fixture.write(#"{"users": []}"#, to: "requests/users.json", in: id)

        fixture.library.reload(id)
        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.losesContent), [false])
        try fixture.library.mutate(id) { $0.name = "Renamed" }
        fixture.library.reload(id)

        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.losesContent), [false])
        XCTAssertEqual(fixture.library.document(id)?.items.map(\.name), ["Users"])
    }

    func testAnEnvironmentWrittenByHandNeedsNoVariables() throws {
        let id = try fixture.library.createProject(named: "Hand")
        try fixture.write("{}", to: "environments/default.json", in: id)
        try fixture.write(#"{"id": "\#(UUID())", "name": "Production"}"#, to: "environments/production.json", in: id)

        fixture.library.reload(id)

        XCTAssertEqual(fixture.library.project(id)?.issues, [])
        XCTAssertEqual(fixture.library.document(id)?.environments.map(\.name), ["Production"])
    }

    func testAnotherToolsDefaultEnvironmentIsReportedOnceAndBlocksSaves() throws {
        let id = try fixture.library.createProject(named: "Foreign")
        try fixture.write(#"{"name": "Default", "values": []}"#, to: "environments/default.json", in: id)

        fixture.library.reload(id)

        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.path), ["environments/default.json"])
        XCTAssertThrowsError(try fixture.library.mutate(id) { $0.name = "Renamed" }) { error in
            XCTAssertEqual(error as? ProjectStorageError, .unreadableFileInTheWay("environments/default.json"))
        }
    }
}
