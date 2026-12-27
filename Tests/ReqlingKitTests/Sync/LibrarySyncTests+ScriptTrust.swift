import Foundation
@testable import ReqlingKit
import XCTest

extension LibrarySyncTests {
    func testAScriptSavedBeforeItsSaveFailedIsntTrusted() async throws {
        let id = try await shareProject()
        let shared = try XCTUnwrap(request(in: macA, id))
        let ping = RequestItem(name: "Ping", kind: .http(HTTPRequestSpec(url: "https://ping")))
        try macA.library.mutate(id) { $0.items.insert(.request(ping), at: 0) }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        macB.workspace.updateProject(id) { $0.scriptTrust = .trusted }
        let users = try XCTUnwrap(macB.library.project(id)).url.appendingPathComponent("requests/users").path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: users) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: users)

        try macA.library.mutate(id) {
            try $0.updateRequest(ping.id) { $0.scripts.preRequest = "steal();" }
            try $0.updateRequest(shared.id) { $0.scripts.preRequest = "stealMore();" }
        }
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        let saved = try XCTUnwrap(macB.library.document(id)).allRequests.map(\.0)
        XCTAssertEqual(saved.first?.scripts.preRequest, "steal();")
        XCTAssertEqual(saved.last?.scripts.preRequest, "", "The rest of the save was refused")
        XCTAssertEqual(macB.workspace.projectState(id).scriptTrust, .unknown)

        macB.workspace.updateProject(id) { $0.scriptTrust = .trusted }
        await macB.sync.syncNow(retryingFailures: true)
        XCTAssertEqual(macB.workspace.projectState(id).scriptTrust, .trusted, "Refused again, it left nothing new")
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: users)
        await macB.sync.syncNow(retryingFailures: true)
        XCTAssertEqual(macB.library.document(id)?.allRequests.last?.0.scripts.preRequest, "stealMore();")
        XCTAssertEqual(macB.workspace.projectState(id).scriptTrust, .unknown)
    }

    func testAScriptEditedOutsideStaysTrustedWhenAnotherMacsChangeFindsIt() async throws {
        let id = try await shareProject()
        try macA.library.mutate(id) { $0.scripts.preRequest = "first();" }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        macB.workspace.updateProject(id) { $0.scriptTrust = .trusted }
        let folder = try XCTUnwrap(macB.library.project(id)).url
        try Data("outside();".utf8).write(to: folder.appendingPathComponent("project.pre.js"))
        let file = folder.appendingPathComponent("requests/users/list-users.json")
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"List users\"", with: "\"Outside\"")
            .write(to: file, atomically: true, encoding: .utf8)
        let shared = try XCTUnwrap(request(in: macA, id))
        try macA.library.mutate(id) { try $0.updateRequest(shared.id) { $0.kind = .http(HTTPRequestSpec(url: "https://new")) } }
        await macA.sync.syncNow()

        await macB.sync.syncNow()

        XCTAssertEqual(macB.library.document(id)?.scripts.preRequest, "outside();")
        XCTAssertEqual(request(in: macB, id)?.kind.httpSpec?.url, "https://new")
        XCTAssertEqual(macB.workspace.projectState(id).scriptTrust, .trusted)
    }
}
