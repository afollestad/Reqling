import Foundation
import ReqlingKit
import XCTest

@testable import Reqling

@MainActor
extension AppModelTests {
    /// A new folder, selected, and where it's kept.
    private func makeFolder(in project: ProjectID) throws -> (id: RequestNodeID, url: URL) {
        model.newFolder()
        let requests = try XCTUnwrap(fixture.library.project(project)).url.appendingPathComponent("requests")
        let url = try XCTUnwrap(FileManager.default.contentsOfDirectory(at: requests, includingPropertiesForKeys: nil).first)
        return (try XCTUnwrap(model.selection?.nodeID), url)
    }

    func testQuittingAsksBeforeLosingFolderEditsThatCouldNotBeWritten() throws {
        let project = try makeProject()
        let (folderID, folder) = try makeFolder(in: project)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        let scripts = try XCTUnwrap(model.containerScripts?.scripts)
        scripts.phase = .preRequest
        let edits: [() -> Void] = [
            { self.model.setAuth(.bearer(token: "a"), forFolder: folderID, in: project) },
            { scripts.source = "let a = 1" }
        ]
        for (index, edit) in edits.enumerated() {
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
            edit()

            XCTAssertFalse(model.confirmTermination())
            XCTAssertEqual(fixture.system.quitConfirmations, index + 1)

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path)
            XCTAssertTrue(model.confirmTermination())
            XCTAssertEqual(fixture.system.quitConfirmations, index + 1, "It saved this time")
        }
        let saved = try XCTUnwrap(fixture.library.document(project)?.folder(folderID))
        XCTAssertEqual(saved.auth, .bearer(token: "a"))
        XCTAssertEqual(saved.scripts.preRequest, "let a = 1")
    }

    func testAFoldersEditsThatCouldNotBeWrittenGoWithItsEditorAndSaySo() throws {
        let project = try makeProject()
        let (folderID, folder) = try makeFolder(in: project)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder.path) }
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        model.setAuth(.bearer(token: "a"), forFolder: folderID, in: project)
        let scripts = try XCTUnwrap(model.containerScripts?.scripts)
        scripts.phase = .preRequest
        scripts.source = "let a = 1"

        model.selection = .project(project)

        XCTAssertNil(model.folderAuthDraft)
        let alert = try XCTUnwrap(model.alert)
        XCTAssertEqual(alert.title, "Unsaved Changes Discarded")
        XCTAssertTrue(alert.message.contains("The auth of “"), alert.message)
        XCTAssertTrue(alert.message.contains("The scripts of"), alert.message)
        XCTAssertTrue(model.confirmTermination())
        XCTAssertEqual(fixture.system.quitConfirmations, 0)
    }
}
