import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// Deletions made here that wait for another Mac's change this one fetched but couldn't take.
@MainActor
extension LibrarySyncTests {
    /// The server deletes whatever version it holds. One nobody edited goes once the rest is taken.
    func testADeletionWaitsForAnEditItsProjectCouldntTake() async throws {
        let others = try await shareProject("Other")
        for refusal in Refusal.allCases {
            let id = try await shareProject("Refusing \(refusal)")
            let deleted = try XCTUnwrap(request(in: macB, id)).id
            let record = SyncRecordID(zone: .project(id), name: deleted.description)
            let unedited = RequestItem(name: "Unedited", kind: .http(HTTPRequestSpec(url: "https://unedited")))
            for project in [id, others] {
                try macA.library.mutate(project) { $0.items.append(.request(unedited)) }
            }
            await macA.sync.syncNow()
            await macB.sync.syncNow()

            try macB.library.mutate(id) { _ = try $0.removeNode(deleted) }
            for project in [id, others] {
                try macB.library.mutate(project) { _ = try $0.removeNode(unedited.id) }
            }
            macA.tick()
            try macA.library.mutate(id) { document in
                try document.updateRequest(deleted) { $0.name = "Edited on A" }
                document.defaultEnvironment.variables.append(Variable(key: "new", value: "a1"))
            }
            await macA.sync.syncNow()
            let restore = try refuse(refusal, in: id)
            await macB.sync.syncNow()

            XCTAssertNotNil(cloud.record(record), "\(refusal)")
            XCTAssertNil(cloud.record(SyncRecordID(zone: .project(others), name: unedited.id.description)), "\(refusal)")

            try restore()
            macB.library.reload(id)
            await syncMacBFallingShort()
            await macB.restart(fallingShort: true)
            await syncMacBFallingShort()
            XCTAssertNotNil(cloud.record(record), "\(refusal)")
            await macB.sync.syncNow(retryingFailures: true)
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                XCTAssertEqual(mac.library.document(id)?.allRequests.map(\.0.name), ["Edited on A"], "\(refusal)")
            }
        }
    }

    func testACurrentValuesResetWaitsForAChangeItsProjectCouldntTake() async throws {
        for refusal in Refusal.allCases {
            let id = try await shareProject("Refusing \(refusal)")
            let scope = CurrentValueScope.environment(id, try XCTUnwrap(macA.library.document(id)).defaultEnvironment.id)
            let values = SyncRecordID(zone: .personal(id), name: SyncRecordID.currentValuesPrefix + scope.environmentID.description)
            macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
            await macA.sync.syncNow()
            await macB.sync.syncNow()

            macB.library.currentValues.reset(in: scope)
            macA.tick()
            macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "two"))], in: scope)
            try macA.library.mutate(id) { $0.defaultEnvironment.variables[1].value = "n3w-s3cret" }
            await macA.sync.syncNow()
            let restore = try refuse(refusal, in: id)
            await macB.sync.syncNow()
            try restore()
            macB.library.reload(id)
            await syncMacBFallingShort()
            XCTAssertNotNil(cloud.record(values), "\(refusal)")
            await macB.sync.syncNow(retryingFailures: true)
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                XCTAssertEqual(
                    mac.library.currentValues.values(in: scope)["session"],
                    .value(TemplateVariable(value: "two")),
                    "\(refusal)"
                )
            }
        }
    }

    /// With no values in iCloud to arrive whole, the first one saved later can still be deleted.
    func testADeletionInAProjectHeldBackWaitsForAWholeFetch() async throws {
        for isNewer in [false, true] {
            let id = try macA.lifecycle.createProject(named: "Newer: \(isNewer)")
            let item = RequestItem(name: "List users", kind: .http(HTTPRequestSpec(url: "https://api")))
            try macA.library.mutate(id) { $0.items = [.request(item)] }
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            let header = SyncRecordID(zone: .project(id), name: SyncRecordID.projectName)
            let record = SyncRecordID(zone: .project(id), name: item.id.description)
            let readable = try XCTUnwrap(cloud.record(header))
            try save(header) { saved in
                saved.payload = isNewer ? saved.payload : .string("not a project")
                saved.schemaVersion += isNewer ? 1 : 0
            }
            await macB.sync.syncNow()
            try macB.library.mutate(id) { _ = try $0.removeNode(item.id) }
            try save(header) { saved in
                saved.payload = readable.payload
                saved.schemaVersion = readable.schemaVersion
            }
            macB.tick()
            try save(record) { saved in
                saved.payload = renamed(saved.payload, to: "Edited elsewhere")
                saved.editedAt = macB.clock
            }
            // For another project's sake, say.
            macB.sync.requestRefetch()
            await macB.sync.syncNow()

            await updateMacBFallingShort()
            await macB.sync.syncNow()
            XCTAssertNotNil(cloud.record(record))
            macB.transport.fallsShort = false
            await macB.sync.syncNow(retryingFailures: true)
            XCTAssertEqual(macB.library.document(id)?.request(item.id)?.name, "Edited elsewhere")

            let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
            macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
            await macB.sync.syncNow()
            let values = SyncRecordID(zone: .personal(id), name: SyncRecordID.currentValuesPrefix + scope.environmentID.description)
            XCTAssertNotNil(cloud.record(values))
            macB.library.currentValues.reset(in: scope)
            await macB.sync.syncNow()
            XCTAssertNil(cloud.record(values))
        }
    }

    func testACurrentValuesResetWaitsForValuesHeldBackForAnUpdate() async throws {
        let id = try await shareProject()
        let environment = try XCTUnwrap(macA.library.document(id)).defaultEnvironment.id
        for scope in [CurrentValueScope.environment(id, environment), .global] {
            macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "two"))], in: scope)
            await macA.sync.syncNow()
            let values = LibraryRecordCoder.currentValuesRecordID(scope)
            try save(values) { $0.schemaVersion += 1 }
            await macB.sync.syncNow()
            macB.library.currentValues.reset(in: scope)
            macB.tick()
            try save(values) { saved in
                saved.schemaVersion -= 1
                saved.editedAt = macB.clock
            }

            await updateMacBFallingShort()
            await macB.sync.syncNow()
            XCTAssertNotNil(cloud.record(values), "\(scope)")
            macB.transport.fallsShort = false
            await macB.sync.syncNow(retryingFailures: true)
            XCTAssertEqual(macB.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "two")), "\(scope)")
        }
    }

    /// An older Mac's records, beside a secret value this Mac's Keychain refuses.
    func testADeletionWaitsForAnOlderMacsEditTheKeychainRefusedAPartOf() async throws {
        let legacy = try seedLegacyProject()
        await macB.sync.syncNow()
        let item = RequestItem(name: "Added", kind: .http(HTTPRequestSpec(url: "https://api")))
        try macB.library.mutate(legacy.id) { $0.items = [.request(item)] }
        await macB.sync.syncNow()
        let record = SyncRecordID(zone: .project(legacy.id), name: item.id.description)

        try macB.library.mutate(legacy.id) { _ = try $0.removeNode(item.id) }
        macB.tick()
        try save(record) { saved in
            saved.payload = renamed(saved.payload, to: "Edited elsewhere")
            saved.editedAt = macB.clock
        }
        try save(legacy.environment) { saved in
            saved.secrets = [legacy.token.description: "new-s3cret"]
            saved.schemaVersion = 1
            saved.editedAt = macB.clock
        }
        macB.storage.secrets.isFailingWrites = true
        await macB.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertNotNil(cloud.record(record))
    }

    func testLeavingAShareDoesntWaitForAChangeItsProjectCouldntTake() async throws {
        let (participant, _) = try await makeParticipant()
        defer { participant.cleanUp() }
        let id = try await share(with: participant)
        try macA.library.mutate(id) { $0.name = "Renamed on A" }
        await macA.sync.syncNow()
        try Data("{".utf8).write(to: participant.storage.projectURL(id).appendingPathComponent("environments/default.json"))
        participant.library.reload(id)
        await participant.sync.syncNow()

        try participant.lifecycle.deleteProject(id)
        await participant.sync.syncNow()

        XCTAssertNil(cloud.shares[.project(id)]?[Self.participantAccount])
    }

    /// What another Mac changed while the project was removed here is still on its way.
    func testADeletionInAProjectAddedBackWaitsForAWholeFetch() async throws {
        let id = try await shareProject()
        let deleted = try XCTUnwrap(request(in: macB, id)).id
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
        macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        let folder = try XCTUnwrap(macB.library.project(id)).url
        macB.lifecycle.removeProject(id)
        macA.tick()
        try macA.library.mutate(id) { document in try document.updateRequest(deleted) { $0.name = "Edited on A" } }
        macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "two"))], in: scope)
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        try macB.lifecycle.addProjectFolder(folder)
        try macB.library.mutate(id) { _ = try $0.removeNode(deleted) }
        macB.library.currentValues.reset(in: scope)
        macB.transport.fallsShort = true
        await macB.sync.syncNow()
        await macB.sync.syncNow()
        XCTAssertNotNil(cloud.record(SyncRecordID(zone: .project(id), name: deleted.description)))
        XCTAssertNotNil(cloud.record(LibraryRecordCoder.currentValuesRecordID(scope)))

        macB.transport.fallsShort = false
        await macB.sync.syncNow(retryingFailures: true)
        XCTAssertEqual(macB.library.document(id)?.request(deleted)?.name, "Edited on A")
        XCTAssertEqual(macB.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "two")))
    }

    /// Only that reset says the project is back.
    func testACurrentValuesResetInAProjectThatLeftARepositoryGoesOut() async throws {
        let id = try await shareProject()
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macB.sync.syncNow()
        await macA.sync.syncNow()
        let repository = macB.storage.projectURL(id).appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        try macA.library.mutate(id) { $0.defaultEnvironment.variables[1].value = "n3w-s3cret" }
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        try FileManager.default.removeItem(at: repository)
        macB.library.currentValues.reset(in: scope)
        await macB.sync.syncNow()

        XCTAssertNil(cloud.record(LibraryRecordCoder.currentValuesRecordID(scope)))
        XCTAssertEqual(macB.library.document(id)?.defaultEnvironment.variables[1].value, "n3w-s3cret")
    }

    /// The other Mac's change to the request comes while it's there, before this one's.
    func testAnEditMadeInARepositoryGoesOutWithTheFirstValueSetOnceItsProjectLeft() async throws {
        for isDeleted in [false, true] {
            let id = try await shareProject()
            let edited = try XCTUnwrap(request(in: macB, id)).id
            let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
            let repository = macB.storage.projectURL(id).appendingPathComponent(".git")
            try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
            if isDeleted {
                try macA.library.mutate(id) { _ = try $0.removeNode(edited) }
            } else {
                try macA.library.mutate(id) { document in try document.updateRequest(edited) { $0.name = "From A" } }
            }
            macA.library.currentValues.apply(["region": .value(TemplateVariable(value: "eu"))], in: scope)
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            macB.tick()
            try macB.library.mutate(id) { document in try document.updateRequest(edited) { $0.name = "From B" } }

            try FileManager.default.removeItem(at: repository)
            macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
            await macB.sync.syncNow()
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                XCTAssertEqual(mac.library.document(id)?.allRequests.map(\.0.name), ["From B"], "Deleted: \(isDeleted)")
                XCTAssertEqual(mac.library.currentValues.values(in: scope).keys.sorted(), ["region", "session"], "Deleted: \(isDeleted)")
            }
        }
    }

    func testAnotherMacsFirstValuesArriveOnceTheirProjectLeftARepository() async throws {
        let id = try macA.lifecycle.createProject(named: "API")
        let staging = RequestEnvironment(name: "Staging", variables: [])
        try macA.library.mutate(id) { $0.environments = [staging] }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        let repository = macB.storage.projectURL(id).appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        let scope = CurrentValueScope.environment(id, staging.id)
        macA.library.currentValues.apply(["region": .value(TemplateVariable(value: "eu"))], in: scope)
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        XCTAssertEqual(macB.library.currentValues.values(in: scope).count, 0)

        try FileManager.default.removeItem(at: repository)
        let other = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: other)
        await macB.sync.syncNow()

        XCTAssertEqual(macB.library.currentValues.values(in: scope).keys.sorted(), ["region"])
    }

    /// It syncs no more while it's in a repository.
    func testDeletionsInAProjectThatLeftARepositoryWaitForAWholeFetch() async throws {
        let id = try await shareProject()
        let deleted = try XCTUnwrap(request(in: macB, id)).id
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(macB.library.document(id)).defaultEnvironment.id)
        macB.library.currentValues.apply(["session": .value(TemplateVariable(value: "one"))], in: scope)
        await macB.sync.syncNow()
        await macA.sync.syncNow()
        let repository = macB.storage.projectURL(id).appendingPathComponent(".git")
        try FileManager.default.createDirectory(at: repository, withIntermediateDirectories: false)
        macA.tick()
        try macA.library.mutate(id) { document in try document.updateRequest(deleted) { $0.name = "Edited on A" } }
        macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "two"))], in: scope)
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        try FileManager.default.removeItem(at: repository)
        try macB.library.mutate(id) { _ = try $0.removeNode(deleted) }
        macB.library.currentValues.reset(in: scope)
        await syncMacBFallingShort()
        XCTAssertNotNil(cloud.record(SyncRecordID(zone: .project(id), name: deleted.description)))
        XCTAssertNotNil(cloud.record(LibraryRecordCoder.currentValuesRecordID(scope)))
        await macB.sync.syncNow(retryingFailures: true)

        XCTAssertEqual(macB.library.document(id)?.request(deleted)?.name, "Edited on A")
        XCTAssertEqual(macB.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "two")))
    }

    /// No edit elsewhere can beat that deletion.
    func testWithdrawingATombstoneDoesntWaitForAWholeFetch() async throws {
        let id = try await shareProject()
        try macB.lifecycle.deleteProject(id)
        await macB.sync.syncNow()
        let trashed = try XCTUnwrap(try FileManager.default.contentsOfDirectory(atPath: macB.storage.trashDirectory.path).first)
        let restored = macB.library.configuration.defaultProjectsDirectory.appendingPathComponent("API.reqling")
        try FileManager.default.moveItem(at: macB.storage.trashDirectory.appendingPathComponent(trashed), to: restored)
        _ = try macB.lifecycle.addProjectFolder(restored)
        macB.sync.store?.update { $0.libraryDeferred = true }

        await updateMacBFallingShort()
        await macB.sync.syncNow()

        XCTAssertNil(cloud.record(LibraryRecordCoder.tombstoneRecordID(id)))
    }

    private enum Refusal: CaseIterable {
        case unreadableFile, unwritableFolder, refusingKeychain
    }

    /// Makes `macB` unable to take changes to `id`, returning what undoes it.
    private func refuse(_ refusal: Refusal, in id: ProjectID) throws -> () throws -> Void {
        let folder = macB.storage.projectURL(id)
        switch refusal {
        case .unreadableFile:
            let file = folder.appendingPathComponent("environments/default.json")
            let contents = try Data(contentsOf: file)
            try Data("{".utf8).write(to: file)
            macB.library.reload(id)
            return { try contents.write(to: file) }
        case .unwritableFolder:
            let environments = folder.appendingPathComponent("environments").path
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: environments)
            return { try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: environments) }
        case .refusingKeychain:
            let secrets = macB.storage.secrets
            secrets.isFailingWrites = true
            return { secrets.isFailingWrites = false }
        }
    }

    /// Reopens `macB` as a version newer than the one that held anything back, to a fetch that falls short.
    private func updateMacBFallingShort() async {
        macB.sync.store?.update { $0.deferredAt = "An older version" }
        await macB.restart(fallingShort: true)
    }

    private func syncMacBFallingShort() async {
        macB.transport.fallsShort = true
        await macB.sync.syncNow()
        macB.transport.fallsShort = false
    }

    /// Changes the server's `id` with `change`, as another Mac would.
    private func save(_ id: SyncRecordID, _ change: (inout SyncRecord) -> Void) throws {
        var record = try XCTUnwrap(cloud.record(id))
        change(&record)
        guard case .saved = cloud.save(record) else {
            return XCTFail("The other Mac's save was refused")
        }
    }
}
