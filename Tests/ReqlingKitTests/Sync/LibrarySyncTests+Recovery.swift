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

    func testAnOutsideEditFoundWhileSavingAnotherMacsChangeIsKept() async throws {
        let (participant, _) = try await makeParticipant()
        defer { participant.cleanUp() }
        for mac in [macB!, participant] {
            let id = try await share(with: participant)
            let ping = RequestItem(name: "Ping", kind: .http(HTTPRequestSpec(url: "https://ping")))
            try macA.library.mutate(id) { $0.items.append(.request(ping)) }
            await macA.sync.syncNow()
            await mac.sync.syncNow()
            let requests = try XCTUnwrap(mac.library.project(id)).url.appendingPathComponent("requests")
            try edit(requests.appendingPathComponent("users/list-users.json"), replacing: "\"List users\"", with: "\"Outside\"")
            try edit(requests.appendingPathComponent("ping.json"), replacing: "https://ping", with: "https://outside")
            let shared = try XCTUnwrap(request(in: macA, id))
            try macA.library.mutate(id) { try $0.updateRequest(shared.id) { $0.kind = .http(HTTPRequestSpec(url: "https://new")) } }
            await macA.sync.syncNow()

            await mac.sync.syncNow()
            await macA.sync.syncNow()

            for mac in [macA!, mac] {
                let saved = try XCTUnwrap(mac.library.document(id)).allRequests.map(\.0)
                XCTAssertEqual(saved.map(\.name), ["Outside", "Ping"])
                XCTAssertEqual(saved.map(\.kind.httpSpec?.url), ["https://new", "https://outside"])
            }
        }
    }

    /// The folder of a request the other Mac changed can't be written; it also changed the one edited here, or didn't.
    func testAnOutsideEditFoundWhenASaveIsRefusedIsKept() async throws {
        for isChangedToo in [false, true] {
            let id = try await shareProject()
            let ping = RequestItem(name: "Ping", kind: .http(HTTPRequestSpec(url: "https://ping")))
            try macA.library.mutate(id) { $0.items.append(.request(ping)) }
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            let requests = try XCTUnwrap(macB.library.project(id)).url.appendingPathComponent("requests")
            let users = requests.appendingPathComponent("users").path
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: users)
            defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: users) }
            try edit(requests.appendingPathComponent("ping.json"), replacing: "https://ping", with: "https://outside")
            let shared = try XCTUnwrap(request(in: macA, id))
            try macA.library.mutate(id) { document in
                try document.updateRequest(shared.id) { $0.name = "From A" }
                if isChangedToo {
                    try document.updateRequest(ping.id) { $0.name = "Ping from A" }
                }
            }
            await macA.sync.syncNow()

            await macB.sync.syncNow()
            XCTAssertTrue(macB.sync.issues.contains { $0.contains("couldn't be saved here") }, macB.sync.issues.description)
            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: users)
            await macB.sync.syncNow(retryingFailures: true)

            let saved = try XCTUnwrap(macB.library.document(id)).allRequests.map(\.0)
            XCTAssertEqual(saved.map(\.name), ["From A", isChangedToo ? "Ping from A" : "Ping"])
            XCTAssertEqual(saved.last?.kind.httpSpec?.url, "https://outside")
        }
    }

    private func edit(_ file: URL, replacing text: String, with outside: String) throws {
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: text, with: outside)
            .write(to: file, atomically: true, encoding: .utf8)
    }

    /// The refused save reads the project again, without the folder, before the watcher has said anything of it.
    func testADeletionIsntTakenToHaveLandedWhenItsFolderCouldntBeRead() async throws {
        let id = try await shareProject()
        let pong = RequestItem(name: "Pong", kind: .http(HTTPRequestSpec(url: "https://pong")))
        let folder = try folderID(in: macA, id)
        try macA.library.mutate(id) { try $0.insert(.request(pong), into: folder) }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        let file = try XCTUnwrap(macB.library.project(id)).url.appendingPathComponent("requests/users/_folder.json")
        let text = try String(contentsOf: file, encoding: .utf8)
        macA.tick()
        try macA.library.mutate(id) { _ = try $0.removeNode(pong.id) }
        await macA.sync.syncNow()
        try "<<<<<<< HEAD\n\(text)".write(to: file, atomically: true, encoding: .utf8)

        await macB.sync.syncNow()
        try text.write(to: file, atomically: true, encoding: .utf8)
        macB.library.reload(id)
        await macB.sync.syncNow(retryingFailures: true)
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.allRequests.map(\.0.name), ["List users"])
        }
    }

    /// Without its digest key, the participant's copy has no bases, so nothing queues the outside edit.
    func testAnOutsideEditFoundWhileASharedProjectStartsOverIsKept() async throws {
        let (participant, _) = try await makeParticipant()
        defer { participant.cleanUp() }
        let id = try await share(with: participant)
        participant.sync.stop()
        try participant.storage.secrets.setSecrets([:], for: .sync)
        let shared = try XCTUnwrap(request(in: macA, id))
        try macA.library.mutate(id) { try $0.updateRequest(shared.id) { $0.kind = .http(HTTPRequestSpec(url: "https://new")) } }
        await macA.sync.syncNow()
        let file = try XCTUnwrap(participant.library.project(id)).url.appendingPathComponent("requests/users/list-users.json")
        let header = #"{"id": "6F9619FF-8B86-4D01-B42D-00CF4FC964FF", "key": "X-Outside", "value": "1"}"#
        try String(contentsOf: file, encoding: .utf8).replacingOccurrences(of: "\"headers\" : [", with: "\"headers\" : [\(header)")
            .write(to: file, atomically: true, encoding: .utf8)

        await participant.sync.start()
        await participant.sync.syncNow()

        let merged = try XCTUnwrap(request(in: participant, id)?.kind.httpSpec)
        XCTAssertEqual(merged.url, "https://new")
        XCTAssertEqual(merged.headers.map(\.key), ["X-Outside"])
    }

    func testAnOutsideDeletionFoundWhileSavingAnotherMacsEditGivesWayToIt() async throws {
        let id = try await shareProject()
        let file = try XCTUnwrap(macB.library.project(id)).url.appendingPathComponent("requests/users/list-users.json")
        try FileManager.default.removeItem(at: file)
        let shared = try XCTUnwrap(request(in: macA, id))
        macA.tick(5)
        try macA.library.mutate(id) { try $0.updateRequest(shared.id) { $0.name = "Edited" } }
        await macA.sync.syncNow()

        await macB.transport.fetchChanges()
        await macB.transport.sendChanges()
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(request(in: mac, id)?.name, "Edited")
        }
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
