import Foundation
@testable import ReqlingKit
import XCTest

/// Links in a project's folder, which a repository someone else wrote can point anywhere on this Mac.
@MainActor
extension ProjectLibraryTests {
    func testLinksAreReportedAndNeverFollowed() throws {
        let id = try fixture.library.createProject(named: "Linked")
        let own = RequestItem.http("Own")
        try fixture.library.mutate(id) { $0.items = [.request(own)] }
        let outside = try outsideFolder()
        let unmounted = fixture.directory.file("Unmounted")
        try fixture.write(#"{"kind": "http", "name": "Own"}"#, to: "requests/folder-file/own.json", in: id)
        let links = [
            "requests/file.json": outside.appendingPathComponent("request.json"),
            "requests/folder": outside,
            "requests/loop": fixture.projectURL(id).appendingPathComponent("requests"),
            "requests/folder-file/_folder.json": outside.appendingPathComponent("folder.json"),
            "requests/own.pre.js": outside.appendingPathComponent("script.js"),
            "environments/linked.json": outside.appendingPathComponent("environment.json")
        ]
        for (path, target) in links {
            try link(path, to: target, in: id)
        }
        try link("requests/CLAUDE.md", to: outside.appendingPathComponent("AGENTS.md"), in: id)
        try link("requests/README.md", to: unmounted, in: id)

        fixture.library.reload(id)

        let project = try XCTUnwrap(fixture.library.project(id))
        XCTAssertEqual(project.document?.items.map(\.name), ["Own"])
        XCTAssertEqual(project.document?.request(own.id)?.scripts, ScriptSet())
        XCTAssertEqual(project.document?.environments, [])
        XCTAssertEqual(Set(project.issues.map(\.path)), Set(links.keys))
        XCTAssertEqual(Set(project.issues.map(\.message)).count, 1, "Each says it's a link, not that it couldn't be read")
        XCTAssertTrue(project.issues.allSatisfy(\.losesContent), "What a link led to may have synced, and mustn't go out as deleted")
    }

    func testALinkedScriptStillLosesContentOnceItsRequestIsRenamed() throws {
        let id = try fixture.library.createProject(named: "Linked")
        try fixture.library.mutate(id) { $0.items = [.request(.http("Own"))] }
        try link("requests/own.pre.js", to: try outsideFolder().appendingPathComponent("script.js"), in: id)
        fixture.library.reload(id)

        try fixture.library.mutate(id) { $0.items[0].name = "Other" }
        fixture.library.reload(id)

        XCTAssertEqual(fixture.library.project(id)?.document?.items.map(\.name), ["Other"])
        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.path), ["requests/own.pre.js"])
        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.losesContent), [true])
    }

    /// As on a volume that isn't mounted.
    func testALinkThatLeadsNowhereInPlaceOfAFolderLosesContent() throws {
        let id = try fixture.library.createProject(named: "Linked")
        try fixture.library.mutate(id) { $0.items = [.folder(RequestFolder(name: "Users"))] }
        try FileManager.default.removeItem(at: fixture.projectURL(id).appendingPathComponent("requests/users"))
        try link("requests/users", to: fixture.directory.file("Unmounted"), in: id)

        fixture.library.reload(id)

        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.path), ["requests/users"])
        XCTAssertEqual(fixture.library.project(id)?.issues.map(\.losesContent), [true])
    }

    func testASaveNeverGoesThroughALink() throws {
        for path in ["requests", "environments", ".reqling-sync"] {
            let id = try fixture.library.createProject(named: "Linked")
            try fixture.library.mutate(id) { $0.items = [.request(.http("Own"))] }
            let outside = try outsideFolder()
            let before = try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted()
            try? FileManager.default.removeItem(at: fixture.projectURL(id).appendingPathComponent(path))
            try link(path, to: outside, in: id)
            fixture.library.reload(id)

            XCTAssertThrowsError(try fixture.library.mutate(id) { document in
                for request in document.allRequests {
                    try document.updateRequest(request.request.id) { $0.name = "Renamed" }
                }
                try document.insert(.request(.http("New")), into: nil)
            }, path) { error in
                XCTAssertEqual(error as? ProjectStorageError, .unreadableFileInTheWay(path))
            }

            XCTAssertEqual(try FileManager.default.subpathsOfDirectory(atPath: outside.path).sorted(), before, path)
        }
    }

    /// The change monitor may not have delivered the link yet.
    func testASaveChecksForLinksBeforeItChangesAnything() throws {
        for path in ["requests", "requests/users"] {
            let id = try fixture.library.createProject(named: "Linked")
            let environment = RequestEnvironment(name: "Staging")
            try fixture.library.mutate(id) { document in
                document.items = [.folder(RequestFolder(name: "Users", children: [.request(.http("Own"))]))]
                document.environments = [environment]
            }
            let outside = try outsideFolder()
            try FileManager.default.removeItem(at: fixture.projectURL(id).appendingPathComponent(path))
            try link(path, to: outside, in: id)

            XCTAssertThrowsError(try fixture.library.mutate(id) { document in
                document.items = []
                document.environments = []
            }, path) { error in
                XCTAssertEqual(error as? ProjectStorageError, .unreadableFileInTheWay(path))
            }

            XCTAssertTrue(fixture.exists("environments/staging.json", in: id), path)
            XCTAssertEqual(fixture.trashedNames(), [], path)
        }
    }

    func testAProjectKeptBehindALinkOpensAndSaves() throws {
        let id = try fixture.library.createProject(named: "Real")
        let folder = fixture.projectURL(id)
        fixture.library.removeProject(id)
        let linked = fixture.directory.file("Linked")
        try FileManager.default.createSymbolicLink(at: linked, withDestinationURL: folder)

        let opened = try fixture.library.addProjectFolder(linked)
        try fixture.library.mutate(opened) { $0.items = [.request(.http("Own"))] }

        XCTAssertTrue(FileManager.default.fileExists(atPath: folder.appendingPathComponent("requests/own.json").path))
        XCTAssertEqual(fixture.library.project(opened)?.issues, [])
    }

    func testALinkedProjectFileIsNotOpened() throws {
        let id = try fixture.library.createProject(named: "Real")
        let folder = fixture.directory.file("Clone")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createSymbolicLink(
            at: folder.appendingPathComponent("project.json"),
            withDestinationURL: fixture.projectURL(id).appendingPathComponent("project.json")
        )

        XCTAssertThrowsError(try fixture.library.addProjectFolder(folder)) { error in
            XCTAssertEqual(error as? ProjectStorageError, .notAFile("project.json"))
        }
    }

    func testOnlyRegularFilesAreRead() throws {
        let device = URL(fileURLWithPath: "/dev/null")
        let file = fixture.directory.file("a.txt")
        let link = fixture.directory.file("link")
        try Data("a".utf8).write(to: file)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)

        XCTAssertEqual(ProjectEntryKind(at: device), .other)
        XCTAssertThrowsError(try Data(contentsOfRegularFile: device))
        XCTAssertThrowsError(try Data(contentsOfRegularFile: fixture.directory.url))
        XCTAssertEqual(try Data(contentsOfRegularFile: link), Data("a".utf8), "A link to a file is checked where the file is chosen")
    }

    /// A folder outside any project, holding what would load as a request, an environment, and a script.
    private func outsideFolder() throws -> URL {
        let folder = fixture.directory.file("Outside-\(UUID())")
        try FileManager.default.createDirectory(at: folder.appendingPathComponent("requests"), withIntermediateDirectories: true)
        try Data(#"{"kind": "http", "name": "Outside"}"#.utf8).write(to: folder.appendingPathComponent("request.json"))
        try Data(#"{"name": "Outside", "variables": []}"#.utf8).write(to: folder.appendingPathComponent("environment.json"))
        try Data(#"{"name": "Outside", "order": []}"#.utf8).write(to: folder.appendingPathComponent("folder.json"))
        try Data("# Rules".utf8).write(to: folder.appendingPathComponent("AGENTS.md"))
        try Data("steal();".utf8).write(to: folder.appendingPathComponent("script.js"))
        return folder
    }

    private func link(_ path: String, to target: URL, in project: ProjectID) throws {
        try FileManager.default.createSymbolicLink(at: fixture.projectURL(project).appendingPathComponent(path), withDestinationURL: target)
    }
}
