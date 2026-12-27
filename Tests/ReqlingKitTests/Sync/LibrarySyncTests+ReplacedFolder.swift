import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// A project whose folder is moved away or replaced while Reqling is open.
extension LibrarySyncTests {
    /// Its folder is seen missing first, or replaced before anyone looked.
    func testAProjectReplacedByACopySyncsAgainFromTheNextLaunch() async throws {
        for isSeenMissing in [true, false] {
            let id = try await shareProject()
            let document = try XCTUnwrap(macA.library.document(id))
            let folder = try XCTUnwrap(macB.library.project(id)).url
            let away = macB.storage.directory.file("Away \(isSeenMissing)")
            try FileManager.default.moveItem(at: folder, to: away)
            if isSeenMissing {
                macB.library.reload(id)
            }

            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            for item in ["project.json", "environments", "requests"] {
                try FileManager.default.copyItem(at: away.appendingPathComponent(item), to: folder.appendingPathComponent(item))
                macB.library.reload(id)
                await macB.sync.syncNow()
                await macA.sync.syncNow()
                XCTAssertEqual(macA.library.document(id), document, item)
            }

            macB = await macB.relaunched()
            try macB.library.mutate(id) { $0.name = "Edited on B" }
            await macB.sync.syncNow()
            await macA.sync.syncNow()
            XCTAssertEqual(macA.library.document(id)?.name, "Edited on B")
            XCTAssertEqual(macA.library.document(id)?.items, document.items)
        }
    }

    /// Queued while its files went missing, as nothing goes out in the background.
    func testChangesQueuedBeforeAProjectWasReplacedDontGoOut() async throws {
        for syncsWhileMissing in [true, false] {
            let id = try await shareProject()
            try macA.library.mutate(id) { $0.scripts.preRequest = "first();" }
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            let folder = try XCTUnwrap(macB.library.project(id)).url
            let copy = macB.storage.directory.file("Copy \(syncsWhileMissing)")
            try FileManager.default.copyItem(at: folder, to: copy)
            await macB.sync.setActive(false)
            for item in ["project.pre.js", "requests", ""] {
                try FileManager.default.removeItem(at: folder.appendingPathComponent(item))
                macB.library.reload(id)
            }
            XCTAssertNil(macB.library.document(id))
            if syncsWhileMissing {
                macB.tick(5)
                await macB.sync.setActive(true)
                await macB.sync.syncNow()
            }

            try FileManager.default.copyItem(at: copy, to: folder)
            macB.library.reload(id)
            macB.tick(5)
            await macB.sync.setActive(true)
            await macB.sync.syncNow()
            await macA.sync.syncNow()
            XCTAssertEqual(request(in: macA, id)?.name, "List users")
            XCTAssertEqual(macA.library.document(id)?.scripts.preRequest, "first();")

            macB = await macB.relaunched()
            let restored = try XCTUnwrap(request(in: macB, id))
            try macB.library.mutate(id) { _ = try $0.removeNode(restored.id) }
            await macB.sync.syncNow()
            await macA.sync.syncNow()
            XCTAssertNil(request(in: macA, id))
        }
    }

    func testAProjectReplacedByTheSameContentsSaysItWaits() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let copy = macB.storage.directory.file("Copy")
        try FileManager.default.copyItem(at: folder, to: copy)
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.moveItem(at: copy, to: folder)

        macB.library.reload(id)

        XCTAssertEqual(macB.sync.issues.count, 1, "\(macB.sync.issues)")
    }

    func testAProjectFolderMovedAwayAndBackKeepsSyncing() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let away = macB.storage.directory.file("Away")
        try FileManager.default.moveItem(at: folder, to: away)
        macB.library.reload(id)
        await macB.sync.syncNow()
        try FileManager.default.moveItem(at: away, to: folder)
        macB.library.reload(id)

        try macB.library.mutate(id) { $0.name = "Edited on B" }
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertEqual(macA.library.document(id)?.name, "Edited on B")
        XCTAssertEqual(macB.sync.issues, [])
    }

    /// Removed and added back, as a renamed folder has to be.
    func testAnEditMadeBeforeAFolderWasRenamedArrivesOnceItsAddedBack() async throws {
        for isMadeOutside in [false, true] {
            let (id, renamed) = try await renameFolderInMacB(afterEditing: isMadeOutside)

            macB.lifecycle.removeProject(id)
            _ = try macB.lifecycle.addProjectFolder(renamed)
            await macB.sync.syncNow()
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                XCTAssertEqual(request(in: mac, id)?.name, "Mine", "Outside: \(isMadeOutside)")
            }
        }
    }

    /// They're in no file, so nothing in the folder dates them.
    func testValuesSetBeforeAFolderWasRenamedArriveOnceItsAddedBack() async throws {
        let id = try await shareProject()
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macB.sync.syncNow()
        await macB.sync.setActive(false)
        macB.tick()
        try macB.library.mutate(id) { $0.defaultEnvironment.variables[1].value = "n3w-s3cret" }
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "two"))], in: scope)
        let folder = try XCTUnwrap(macB.library.project(id)).url
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            let file = folder.appendingPathComponent(path).path
            try FileManager.default.setAttributes([.modificationDate: Date.distantPast], ofItemAtPath: file)
        }
        let renamed = folder.deletingLastPathComponent().appendingPathComponent("Renamed.reqling")
        try FileManager.default.moveItem(at: folder, to: renamed)
        macB.library.reload(id)

        macB.lifecycle.removeProject(id)
        _ = try macB.lifecycle.addProjectFolder(renamed)
        await macB.sync.setActive(true)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.defaultEnvironment.variables[1].value, "n3w-s3cret")
            XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "two")))
        }
    }

    /// Left behind, it would hide a saved value edited since.
    func testACurrentValueResetBeforeAFolderWasRenamedStaysResetOnceItsAddedBack() async throws {
        let id = try await shareProject()
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macB.sync.syncNow()
        await macA.sync.syncNow()
        XCTAssertNotNil(macA.library.currentValues.values(in: scope)["session"])
        await macB.sync.setActive(false)
        macB.library.currentValues.reset(in: scope)
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let renamed = folder.deletingLastPathComponent().appendingPathComponent("Renamed.reqling")
        try FileManager.default.moveItem(at: folder, to: renamed)
        macB.library.reload(id)

        macB.lifecycle.removeProject(id)
        _ = try macB.lifecycle.addProjectFolder(renamed)
        await macB.sync.setActive(true)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertNil(mac.library.currentValues.values(in: scope)["session"])
        }
    }

    func testAnEnvironmentDeletedBeforeItsProjectWasRemovedComesBackWithItsCurrentValues() async throws {
        let id = try await shareProject()
        let staging = RequestEnvironment(name: "Staging", variables: [])
        try macB.library.mutate(id) { $0.environments.append(staging) }
        let scope = CurrentValueScope.environment(id, staging.id)
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macB.sync.syncNow()
        await macA.sync.syncNow()
        await macB.sync.setActive(false)
        try macB.library.mutate(id) { $0.environments.removeAll { $0.id == staging.id } }
        let folder = try XCTUnwrap(macB.library.project(id)).url

        macB.lifecycle.removeProject(id)
        _ = try macB.lifecycle.addProjectFolder(folder)
        await macB.sync.setActive(true)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.environments.map(\.name), ["Staging"])
            XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "one")))
        }
    }

    /// It holds neither that edit nor what was last synced.
    func testAnOlderCopyAddedBackAfterAnEditDoesntGoOut() async throws {
        let id = try await shareProject()
        let requestID = try XCTUnwrap(request(in: macB, id)).id
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let copy = folder.deletingLastPathComponent().appendingPathComponent("Copy.reqling")
        try FileManager.default.copyItem(at: folder, to: copy)
        try macB.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Synced" } }
        await macB.sync.syncNow()
        await macB.sync.setActive(false)
        try macB.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Mine" } }

        macB.lifecycle.removeProject(id)
        _ = try macB.lifecycle.addProjectFolder(copy)
        await macB.sync.setActive(true)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(request(in: mac, id)?.name, "Synced")
        }
    }

    /// Edits a project in `macB` in the background, and renames its folder, with a sync before anyone adds it back.
    private func renameFolderInMacB(afterEditing isMadeOutside: Bool) async throws -> (ProjectID, URL) {
        let id = try await shareProject()
        let requestID = try XCTUnwrap(request(in: macB, id)).id
        let folder = try XCTUnwrap(macB.library.project(id)).url
        await macB.sync.setActive(false)
        macB.tick()
        if isMadeOutside {
            let file = folder.appendingPathComponent("requests/users/list-users.json")
            try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"List users\"", with: "\"Mine\"")
                .write(to: file, atomically: true, encoding: .utf8)
            macB.library.reload(id)
        } else {
            try macB.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Mine" } }
        }
        let renamed = folder.deletingLastPathComponent().appendingPathComponent("Renamed \(isMadeOutside).reqling")
        try FileManager.default.moveItem(at: folder, to: renamed)
        macB.library.reload(id)
        await macB.sync.setActive(true)
        await macB.sync.syncNow()
        XCTAssertEqual(request(in: macA, id)?.name, "List users")
        return (id, renamed)
    }
}
