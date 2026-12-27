import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// What sync keeps across a quit, how a project comes back after leaving, and how resets reach the other Mac.
@MainActor
extension LibrarySyncTests {
    func testADeletionMadeJustBeforeAQuitStillReachesTheOtherMac() async throws {
        let id = try await shareProject()

        try macA.lifecycle.deleteProject(id)
        await macA.restart()
        await macB.sync.syncNow()

        XCTAssertNil(macB.library.project(id))
        XCTAssertEqual(macB.storage.trashedNames(), ["API.reqling"])
        XCTAssertFalse(cloud.zones.contains(.project(id)))
    }

    /// A pending question about deletions outlives a quit; declining keeps the projects here, and adding one back
    /// withdraws its deletion, so it returns on the Mac that deleted it.
    func testAConfirmationOutlivesAQuitAndDecliningKeepsTheProjects() async throws {
        let first = try await shareProject("One")
        let second = try await shareProject("Two")
        try macA.lifecycle.deleteProject(first)
        try macA.lifecycle.deleteProject(second)
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        await macB.restart()
        XCTAssertEqual(Set(caseValues(macB.sync.status)), [first, second])

        await macB.sync.confirmDeletions(false)
        try macB.library.mutate(first) { $0.name = "Kept on B" }
        await macB.sync.syncNow()

        XCTAssertEqual(macB.library.document(first)?.name, "Kept on B")
        XCTAssertEqual(macB.storage.trashedNames(), [])
        XCTAssertFalse(cloud.zones.contains(.project(first)), "Kept on this Mac only")

        let folder = try XCTUnwrap(macB.library.project(first)).url
        macB.lifecycle.removeProject(first)
        _ = try macB.lifecycle.addProjectFolder(folder)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertNil(cloud.record(LibraryRecordCoder.tombstoneRecordID(first)))
        XCTAssertEqual(macA.library.document(first)?.name, "Kept on B")
        XCTAssertNil(macA.library.project(second))
    }

    func testAProjectAddedBackAfterBeingRemovedCatchesUpOnWhatItMissed() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url

        macB.lifecycle.removeProject(id)
        try macA.library.mutate(id) {
            $0.name = "Renamed while removed"
            try $0.insert(.request(RequestItem(name: "Added while removed", kind: .http(HTTPRequestSpec()))), into: nil)
        }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        _ = try macB.lifecycle.addProjectFolder(folder)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertEqual(macB.library.document(id)?.name, "Renamed while removed")
        XCTAssertEqual(macB.library.document(id)?.allRequests.map(\.0.name).sorted(), ["Added while removed", "List users"])
        XCTAssertEqual(macA.library.document(id)?.name, "Renamed while removed")
    }

    /// Each alone, since either one coming fetches both again.
    func testAnEditOrAValueThatComesWhileAFolderIsMissingArrivesOnceItsBack() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let away = macB.storage.directory.file("Away")
        let edits: [(inout ProjectDocument) -> Void] = [
            { $0.name = "Renamed" },
            { $0.defaultEnvironment.variables[1].value = "rotated" }
        ]
        for edit in edits {
            try FileManager.default.moveItem(at: folder, to: away)
            macB = await macB.relaunched()
            try macA.library.mutate(id) { edit(&$0) }
            await macA.sync.syncNow()
            await macB.sync.syncNow()

            try FileManager.default.moveItem(at: away, to: folder)
            macB = await macB.relaunched()
            await macB.sync.syncNow()

            let sent = try XCTUnwrap(macA.library.document(id))
            let arrived = try XCTUnwrap(macB.library.document(id))
            XCTAssertEqual(arrived.name, sent.name)
            XCTAssertEqual(arrived.defaultEnvironment.variables, sent.defaultEnvironment.variables)
        }
    }

    func testAValueYouGaveASharedProjectWhileItsFolderWasMissingArrivesOnceItsBack() async throws {
        var (mac, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer {
            mac.cleanUp()
            other.cleanUp()
        }
        await other.sync.start()
        let id = try await share(with: other)
        await mac.sync.syncNow()
        let folder = try XCTUnwrap(mac.library.project(id)).url
        let away = mac.storage.directory.file("Away")
        for value in ["first", "rotated"] {
            let isMissing = value == "rotated"
            if isMissing {
                try FileManager.default.moveItem(at: folder, to: away)
                mac = await mac.relaunched()
            }
            other.tick(5)
            try other.library.mutate(id) { $0.defaultEnvironment.variables[1].value = value }
            await other.sync.syncNow()
            await mac.sync.syncNow()
            if isMissing {
                try FileManager.default.moveItem(at: away, to: folder)
                mac = await mac.relaunched()
                await mac.sync.syncNow()
            }

            XCTAssertEqual(mac.library.document(id)?.defaultEnvironment.variables[1].value, value)
        }
    }

    func testAProjectMissingAtLaunchSyncsAgainFromTheNextOne() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let away = macB.storage.directory.file("Away")
        try FileManager.default.moveItem(at: folder, to: away)
        macB = await macB.relaunched()
        let shared = try XCTUnwrap(request(in: macA, id))

        // Copied back one item at a time, while the other Mac edits it.
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for item in ["project.json", "environments", "requests"] {
            try FileManager.default.moveItem(at: away.appendingPathComponent(item), to: folder.appendingPathComponent(item))
            macB.library.reload(id)
            macA.tick(5)
            try macA.library.mutate(id) { try $0.updateRequest(shared.id) { $0.name = "Edited before \(item)" } }
            await macA.sync.syncNow()
            await macB.sync.syncNow()
        }
        try macB.library.mutate(id) { try $0.updateRequest(shared.id) { $0.kind = .http(HTTPRequestSpec(url: "https://b")) } }
        await macB.sync.syncNow()
        XCTAssertEqual(request(in: macB, id)?.name, "List users")
        XCTAssertEqual(macB.sync.issues.count, 1, "\(macB.sync.issues)")
        await macA.sync.syncNow()
        XCTAssertEqual(request(in: macA, id)?.kind.httpSpec?.url, "{{baseUrl}}/users")

        macB = await macB.relaunched()
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertEqual(macB.sync.issues, [])
        for mac in [macA!, macB!] {
            XCTAssertEqual(request(in: mac, id)?.name, "Edited before requests")
            XCTAssertEqual(request(in: mac, id)?.kind.httpSpec?.url, "https://b")
        }
    }

    func testAProjectRemovedWhileSyncWasOffStaysRemoved() async throws {
        let id = try await shareProject()

        macB.sync.stop()
        macB.lifecycle.removeProject(id)
        await macB.sync.start()
        try macA.library.mutate(id) { $0.name = "Renamed" }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        await macB.restart()

        XCTAssertNil(macB.library.project(id))
        XCTAssertEqual(macB.sync.deferredProjects, [])
    }

    func testResettingGlobalCurrentValuesReachesTheOtherMac() async throws {
        macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "abc"))], in: .global)
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        XCTAssertEqual(macB.library.currentValues.values(in: .global)["session"], .value(TemplateVariable(value: "abc")))

        macB.library.currentValues.reset(in: .global)
        await macB.sync.syncNow()
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertNil(macA.library.currentValues.values(in: .global)["session"])
        XCTAssertNil(macB.library.currentValues.values(in: .global)["session"])
    }

    /// Values one Mac changed outlive their reset on another that hadn't seen the change.
    func testCurrentValuesChangedOnOneMacSurviveTheirResetOnAnother() async throws {
        let id = try await shareProject()
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(macA.library.document(id)).defaultEnvironment.id)
        macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        macB.library.currentValues.reset(in: scope)
        await macB.sync.syncNow()
        macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "two"))], in: scope)
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertEqual(macA.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "two")))
        XCTAssertEqual(macB.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "two")))
    }

    /// A project added back while sync was off syncs again, as one added back while it runs does.
    func testAProjectAddedBackWhileSyncWasOffSyncsAgain() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url
        let requestID = try XCTUnwrap(request(in: macB, id)).id

        macB.lifecycle.removeProject(id)
        await macB.sync.syncNow()
        macB.sync.stop()
        _ = try macB.lifecycle.addProjectFolder(folder)
        await macB.sync.start()
        macA.tick()
        try macA.library.mutate(id) { $0.name = "Renamed on A" }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        macB.tick()
        try macB.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Renamed on B" } }
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertEqual(macB.library.document(id)?.name, "Renamed on A")
        XCTAssertEqual(request(in: macA, id)?.name, "Renamed on B")
    }

    /// A synced project that fell off a set-aside list with its folder gone too is fetched whole again, never rebuilt
    /// from what changed, which would delete the rest everywhere.
    func testAProjectLostWithTheListComesBackWholeAndDeletesNothing() async throws {
        let id = try await shareProject()
        let folder = try XCTUnwrap(macB.library.project(id)).url

        macB.sync.stop()
        macB.lifecycle.removeProject(id)
        try FileManager.default.removeItem(at: folder)
        macB.library.registryWasSetAside = true
        await macB.sync.start()
        try macA.library.mutate(id) { $0.name = "Renamed" }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertEqual(macB.library.document(id)?.name, "Renamed")
        XCTAssertEqual(request(in: macB, id)?.name, "List users")
        XCTAssertEqual(request(in: macA, id)?.name, "List users")
    }

    /// A project this Mac deleted and then put back from the Trash syncs again, rather than reading as deleted elsewhere.
    func testAProjectPutBackFromTheTrashSyncsAgain() async throws {
        let id = try await shareProject()
        try macA.lifecycle.deleteProject(id)
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        let trashed = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: macA.storage.trashDirectory.path).first)
        let restored = macA.library.configuration.defaultProjectsDirectory.appendingPathComponent("API.reqling")
        try FileManager.default.moveItem(at: macA.storage.trashDirectory.appendingPathComponent(trashed), to: restored)
        _ = try macA.lifecycle.addProjectFolder(restored)
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertEqual(macA.sync.deferredProjects, [])
        XCTAssertTrue(macA.sync.issues.isEmpty, "\(macA.sync.issues)")
        XCTAssertTrue(cloud.zones.contains(.project(id)))
        XCTAssertNil(cloud.record(LibraryRecordCoder.tombstoneRecordID(id)))
        XCTAssertEqual(request(in: macB, id)?.name, "List users")
    }

    /// A project put back and then reopened before its tombstone's deletion went out still withdraws the tombstone, so
    /// other Macs keep sending its edits.
    func testAProjectPutBackWithdrawsItsTombstoneAcrossARelaunch() async throws {
        let id = try await shareProject()
        try macA.lifecycle.deleteProject(id)
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        let trashed = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: macA.storage.trashDirectory.path).first)
        let restored = macA.library.configuration.defaultProjectsDirectory.appendingPathComponent("API.reqling")
        try FileManager.default.moveItem(at: macA.storage.trashDirectory.appendingPathComponent(trashed), to: restored)
        _ = try macA.lifecycle.addProjectFolder(restored)
        await macA.restart()
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        try macB.library.mutate(id) { $0.name = "Edited on B" }
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertNil(cloud.record(LibraryRecordCoder.tombstoneRecordID(id)))
        XCTAssertEqual(macA.library.document(id)?.name, "Edited on B")
    }
}
