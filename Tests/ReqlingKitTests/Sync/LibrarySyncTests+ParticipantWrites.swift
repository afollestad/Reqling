import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// What someone who can edit a shared project may write to its zone past what Reqling itself would, as the owner's Mac
/// takes it.
extension LibrarySyncTests {
    /// Written twice, since the first would only be taken as agreed, and the second, a change to it, would win as an
    /// edit; and also as if iCloud didn't say who wrote it.
    func testValuesAParticipantWritesNeverReplaceTheOwners() async throws {
        for author in [SyncRecord.Author.account(Self.participantAccount), nil] {
            let id = try await shareProject()
            let scope = CurrentValueScope.environment(id, try XCTUnwrap(macA.library.document(id)).defaultEnvironment.id)
            macA.library.currentValues.apply(["session": .value(TemplateVariable(value: "mine"))], in: scope)
            await macA.sync.syncNow()
            cloud.share(.project(id), with: Self.participantAccount)
            await macA.sync.syncNow()
            let secrets = try macA.storage.secrets.secrets(for: .project(id))

            try await writeLegacyValues("first", to: id, by: author)
            try await writeLegacyValues("second", to: id, by: author)

            XCTAssertEqual(macA.library.document(id)?.defaultEnvironment.variables[0].value, "second", "The rest of the edit arrives")
            XCTAssertFalse(secrets.isEmpty)
            XCTAssertEqual(try macA.storage.secrets.secrets(for: .project(id)), secrets)
            XCTAssertEqual(macA.library.currentValues.values(in: scope), ["session": .value(TemplateVariable(value: "mine"))])
        }
    }

    func testDeletingAProjectsOwnOrItsDefaultEnvironmentsRecordIsUndone() async throws {
        for deletesDefault in [false, true] {
            let id = try await shareProject()
            cloud.share(.project(id), with: Self.participantAccount)
            await macA.sync.syncNow()
            let document = try XCTUnwrap(macA.library.document(id))
            let name = deletesDefault ? document.defaultEnvironment.id.description : SyncRecordID.projectName
            let recordID = SyncRecordID(zone: .project(id), name: name)
            let saved = try XCTUnwrap(cloud.record(recordID))

            _ = cloud.delete(recordID)
            await macA.sync.syncNow()
            await macB.sync.syncNow()

            XCTAssertEqual(cloud.record(recordID)?.payload, saved.payload, name)
            XCTAssertEqual(macA.library.document(id), document, name)
            XCTAssertEqual(macB.library.document(id), document, name)

            macA.tick()
            try macA.library.mutate(id) { $0.name = "Renamed \(deletesDefault)" }
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            XCTAssertEqual(macB.library.document(id)?.name, "Renamed \(deletesDefault)", "It still syncs")
        }
    }

    /// The other Mac restores the record while an edit to it waits here, in the background.
    func testAnEditOutlivesAnotherMacsRestoreOfItsRecord() async throws {
        for deletesDefault in [false, true] {
            let id = try await shareProject()
            let document = try XCTUnwrap(macA.library.document(id))
            let name = deletesDefault ? document.defaultEnvironment.id.description : SyncRecordID.projectName
            await macB.sync.setActive(false)
            try macB.library.mutate(id) {
                $0.name = "Edited on B"
                $0.defaultEnvironment.variables[0].value = "https://b"
            }

            _ = cloud.delete(SyncRecordID(zone: .project(id), name: name))
            await macB.sync.syncNow()
            macA.tick()
            await macA.sync.syncNow()
            await macB.sync.syncNow()
            await macB.sync.setActive(true)
            await macB.sync.syncNow()
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                let document = mac.library.document(id)
                XCTAssertEqual(document?.name, "Edited on B", name)
                XCTAssertEqual(document?.defaultEnvironment.variables[0].value, "https://b", name)
            }
        }
    }

    /// A relaunch before the record goes out again still sends it.
    func testARecordKeptJustBeforeAQuitIsStillRestored() async throws {
        let id = try await shareProject()
        let recordID = SyncRecordID(zone: .project(id), name: SyncRecordID.projectName)
        _ = cloud.delete(recordID)
        cloud.saveFailure = "The network is down."
        await macA.sync.syncNow()
        XCTAssertNil(cloud.record(recordID))
        cloud.saveFailure = nil

        await macA.restart()
        await macA.sync.syncNow()

        XCTAssertNotNil(cloud.record(recordID))
    }

    /// What a participant last wrote can arrive only once the owner has stopped sharing.
    func testValuesAParticipantWroteArentTakenOnceSharingStops() async throws {
        let id = try await shareProject()
        let environment = try XCTUnwrap(macA.library.document(id)).defaultEnvironment
        let secrets = try macA.storage.secrets.secrets(for: .project(id))
        cloud.share(.project(id), with: Self.participantAccount)
        await macA.sync.syncNow()

        try await writeLegacyValues("theirs", to: id, by: .account(Self.participantAccount), stoppingSharing: true)

        XCTAssertEqual(macA.library.document(id)?.defaultEnvironment.variables[0].value, "theirs")
        XCTAssertEqual(try macA.storage.secrets.secrets(for: .project(id)), secrets)
        XCTAssertTrue(macA.library.currentValues.values(in: .environment(id, environment.id)).isEmpty)
    }

    /// An older Mac of the owner's that hasn't seen the project move still writes values there, shared or not. They come
    /// over, and leave the zone others can read. A record iCloud names no one for is the owner's while it isn't shared.
    func testValuesTheOwnersOlderMacWritesStillMoveOver() async throws {
        for (author, isShared) in [(SyncRecord.Author.account(try XCTUnwrap(cloud.account)), true), (nil, false)] {
            let id = try await shareProject()
            let environment = try XCTUnwrap(macA.library.document(id)).defaultEnvironment
            let scope = CurrentValueScope.environment(id, environment.id)
            if isShared {
                cloud.share(.project(id), with: Self.participantAccount)
            }
            await macA.sync.syncNow()

            try await writeLegacyValues("first", to: id, by: author)
            try await writeLegacyValues("second", to: id, by: author)

            XCTAssertEqual(try macA.storage.secrets.secrets(for: .project(id)).values.sorted(), ["s-second"])
            XCTAssertEqual(macA.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "second")))
            XCTAssertEqual(cloud.record(SyncRecordID(zone: .project(id), name: environment.id.description))?.secrets, [:])
            XCTAssertNil(cloud.record(SyncRecordID(zone: .project(id), name: SyncRecordID.currentValuesPrefix + environment.id.description)))
        }
    }

    /// A participant's save keeps the secret values it doesn't send, so one that gets in between the owner's Mac taking
    /// what an older Mac left and clearing it leaves them for others to read, now under the participant's name.
    func testAParticipantsEditDoesntKeepTheOwnersValuesFromClearing() async throws {
        let id = try await shareProject()
        cloud.share(.project(id), with: Self.participantAccount)
        await macA.sync.syncNow()
        try await writeLegacyValues("first", to: id, by: .currentUser)
        cloud.saveFailure = "The quota is full."
        try await writeLegacyValues("older", to: id, by: .currentUser)
        XCTAssertEqual(try macA.storage.secrets.secrets(for: .project(id)).values.sorted(), ["s-older"])

        cloud.saveFailure = nil
        XCTAssertEqual(try defaultEnvironmentRecord(of: id).secrets?.values.sorted(), ["s-older"])
        try saveDefaultEnvironment(of: id, by: .account(Self.participantAccount)) { $0.secrets = nil }
        for _ in 0..<3 {
            await macA.sync.syncNow(retryingFailures: true)
        }

        XCTAssertEqual(try defaultEnvironmentRecord(of: id).secrets, [:])
        XCTAssertEqual(try macA.storage.secrets.secrets(for: .project(id)).values.sorted(), ["s-older"])
    }

    /// The clear itself can lose to a participant's edit, whose record settling the conflict takes in its place.
    func testAClearThatLosesToAParticipantsEditGoesAgain() async throws {
        let id = try await shareProject()
        cloud.share(.project(id), with: Self.participantAccount)
        await macA.sync.syncNow()
        try await writeLegacyValues("first", to: id, by: .currentUser)
        try await writeLegacyValues("older", to: id, by: .currentUser, syncing: false)
        await macA.transport.fetchChanges()
        macA.transport.sendBatch()
        XCTAssertEqual(try defaultEnvironmentRecord(of: id).secrets?.values.sorted(), ["s-older"], "Only the clear is left to send")

        var document = try XCTUnwrap(macA.library.document(id))
        document.defaultEnvironment.variables[0].value = "https://theirs"
        let edited = try ProjectRecordCoder.records(for: document)
        try saveDefaultEnvironment(of: id, by: .account(Self.participantAccount)) { record in
            record.secrets = nil
            record.payload = try XCTUnwrap(edited[record.id]).payload
        }
        macA.transport.sendBatch()
        for _ in 0..<3 {
            await macA.sync.syncNow()
        }

        XCTAssertEqual(try defaultEnvironmentRecord(of: id).secrets, [:])
        XCTAssertEqual(macA.library.document(id)?.defaultEnvironment.variables[0].value, "https://theirs")
    }

    /// A save by the owner's Mac names the owner for whatever secret values it leaves there, and their other Macs take
    /// what the owner saved. A participant can also lower the schema version clearing them waits for.
    func testTheOwnersEditNeverPassesOnAParticipantsValues() async throws {
        for lowersVersion in [false, true] {
            let id = try await shareProject()
            cloud.share(.project(id), with: Self.participantAccount)
            for mac in [macA, macB] {
                await mac?.sync.syncNow()
            }
            try await writeLegacyValues("first", to: id, by: .currentUser)
            await macB.sync.syncNow()
            try await writeLegacyValues("older", to: id, by: .currentUser, syncing: false)
            for mac in [macA, macB] {
                await mac?.transport.fetchChanges()
            }
            macA.tick()
            try saveDefaultEnvironment(of: id, by: .account(Self.participantAccount)) { record in
                record.secrets = record.secrets?.mapValues { _ in "theirs" }
            }
            if lowersVersion {
                try save(SyncRecordID.projectName, of: id, by: .account(Self.participantAccount)) { $0.schemaVersion = 1 }
            }

            await macA.transport.fetchChanges()
            macA.tick()
            try macA.library.mutate(id) { $0.defaultEnvironment.variables[0].value = "https://edited" }
            macA.transport.sendBatch()
            await macB.sync.syncNow()
            for _ in 0..<3 {
                await macA.sync.syncNow()
                await macB.sync.syncNow()
            }

            XCTAssertEqual(try defaultEnvironmentRecord(of: id).secrets, [:])
            for mac in [macA, macB] {
                XCTAssertEqual(try mac?.storage.secrets.secrets(for: .project(id)).values.sorted(), ["s-older"])
                XCTAssertEqual(mac?.library.document(id)?.defaultEnvironment.variables[0].value, "https://edited")
            }
        }
    }

    /// The owner's Mac holds a record back while it lacks a value the owner left there, but not once someone else has
    /// replaced it.
    func testARecordWaitingForAValueNeverPassesOnAParticipants() async throws {
        let id = try await shareProject()
        cloud.share(.project(id), with: Self.participantAccount)
        await macA.sync.syncNow()
        let added = Variable(key: "added", value: "", isSecret: true)
        var document = try XCTUnwrap(macA.library.document(id))
        document.defaultEnvironment.variables.append(added)
        let written = try ProjectRecordCoder.records(for: document)
        let token = document.defaultEnvironment.variables[1].id.description
        try saveDefaultEnvironment(of: id, by: .currentUser) { record in
            record.payload = try XCTUnwrap(written[record.id]).payload
            record.secrets = [token: "s3cret", added.id.description: "s-added"]
            record.schemaVersion = 1
        }
        await macA.transport.fetchChanges()
        XCTAssertEqual(Array(try macA.storage.secrets.secrets(for: .project(id)).values), ["s3cret"], "It waits to be fetched again")
        try saveDefaultEnvironment(of: id, by: .account(Self.participantAccount)) { $0.secrets?[added.id.description] = "theirs" }

        for _ in 0..<3 {
            await macA.sync.syncNow()
        }
        try macA.library.mutate(id) { $0.defaultEnvironment.variables[0].value = "https://edited" }
        for _ in 0..<2 {
            await macA.sync.syncNow()
        }

        XCTAssertEqual(try defaultEnvironmentRecord(of: id).secrets, [:])
        XCTAssertEqual(Array(try macA.storage.secrets.secrets(for: .project(id)).values), ["s3cret"])
    }

    /// A lowered version is nothing this Mac takes, so the fetch itself must get the header sent again.
    func testAnEditWaitingForALoweredVersionStillGoesOut() async throws {
        let id = try await projectWithAnEditWaitingForItsHeader()

        try await assertTheEditGoesOut(in: id)
    }

    /// The header went up, but its answer was lost, so only a fetch says so.
    func testAnEditWaitingForAHeaderSavedUnansweredStillGoesOut() async throws {
        let id = try await projectWithAnEditWaitingForItsHeader()
        let header = SyncRecordID(zone: .project(id), name: SyncRecordID.projectName)
        await macA.transport.fetchChanges()
        let sent = try XCTUnwrap(macA.sync.record(for: header))
        XCTAssertNil(macA.sync.record(for: try defaultEnvironmentRecord(of: id).id), "Dropped, to wait for the header")
        macA.transport.cancelPending(in: .project(id))
        macA.transport.enqueue([.save(header)])
        _ = cloud.save(sent)

        try await assertTheEditGoesOut(in: id)
    }

    // MARK: - Helpers

    /// A project whose environment here has an edit to send, and on the server a participant's secrets, which this Mac
    /// clears only once the header says a version the participant lowered.
    private func projectWithAnEditWaitingForItsHeader() async throws -> ProjectID {
        let id = try await shareProject()
        let token = try XCTUnwrap(macA.library.document(id)).defaultEnvironment.variables[1].id.description
        cloud.share(.project(id), with: Self.participantAccount)
        await macA.sync.syncNow()
        for value in ["first", "second"] {
            macA.tick()
            try saveDefaultEnvironment(of: id, by: .currentUser) {
                $0.secrets = [token: value]
                $0.schemaVersion = 1
                $0.editedAt = self.cloud.clock
            }
            await macA.transport.fetchChanges()
            // All but clearing the second, which the participant gets in ahead of.
            macA.transport.sendBatch()
            if value == "first" {
                await macA.sync.syncNow()
            }
        }
        macA.tick()
        try macA.library.mutate(id) { $0.defaultEnvironment.variables[0].value = "https://edited" }
        try saveDefaultEnvironment(of: id, by: .account(Self.participantAccount)) { $0.secrets = [token: "theirs"] }
        try save(SyncRecordID.projectName, of: id, by: .account(Self.participantAccount)) { $0.schemaVersion = 1 }
        return id
    }

    private func assertTheEditGoesOut(in id: ProjectID, file: StaticString = #filePath, line: UInt = #line) async throws {
        for _ in 0..<3 {
            await macA.sync.syncNow()
        }

        let record = try defaultEnvironmentRecord(of: id)
        XCTAssertTrue(record.payload.prettyPrinted().contains("https://edited"), file: file, line: line)
        XCTAssertEqual(record.secrets, [:], file: file, line: line)
    }

    private func defaultEnvironmentRecord(of id: ProjectID) throws -> SyncRecord {
        let environment = try XCTUnwrap(macA.library.document(id)).defaultEnvironment.id
        return try XCTUnwrap(cloud.record(SyncRecordID(zone: .project(id), name: environment.description)))
    }

    /// Saves the server's version of the default environment as `author`, with `change` made to it.
    private func saveDefaultEnvironment(of id: ProjectID, by author: SyncRecord.Author, _ change: (inout SyncRecord) throws -> Void) throws {
        try save(defaultEnvironmentRecord(of: id).id.name, of: id, by: author, change)
    }

    private func save(
        _ name: String,
        of id: ProjectID,
        by author: SyncRecord.Author,
        _ change: (inout SyncRecord) throws -> Void
    ) throws {
        var record = try XCTUnwrap(cloud.record(SyncRecordID(zone: .project(id), name: name)))
        try change(&record)
        guard case .saved = cloud.save(record, by: author) else {
            return XCTFail("The save was refused")
        }
    }

    /// Saves the default environment as `author`, with `value` for its first variable, its secret one, and a current
    /// value, where a Mac before `personal` keeps each, then, when `syncing`, syncs Mac A until it has nothing left to do.
    private func writeLegacyValues(
        _ value: String,
        to id: ProjectID,
        by author: SyncRecord.Author?,
        stoppingSharing: Bool = false,
        syncing: Bool = true
    ) async throws {
        macA.tick()
        var document = try XCTUnwrap(macA.library.document(id))
        document.defaultEnvironment.variables[0].value = value
        let environment = document.defaultEnvironment
        let recordID = SyncRecordID(zone: .project(id), name: environment.id.description)
        var record = try XCTUnwrap(ProjectRecordCoder.records(for: document)[recordID])
        record.secrets = [environment.variables[1].id.description: "s-" + value]
        record.schemaVersion = 1
        record.systemFields = cloud.record(recordID)?.systemFields
        record.editedAt = cloud.clock
        let valuesID = SyncRecordID(zone: .project(id), name: SyncRecordID.currentValuesPrefix + environment.id.description)
        // Another Mac's saves, which a failure set for this one doesn't stop.
        let failure = cloud.saveFailure
        cloud.saveFailure = nil
        for written in [record, try legacyValues(valuesID, session: value)] {
            guard case .saved = cloud.save(written, by: author) else {
                return XCTFail("The save was refused")
            }
        }
        cloud.saveFailure = failure
        if stoppingSharing {
            cloud.stopSharing(.project(id))
        }
        for _ in 0..<(syncing ? 3 : 0) {
            await macA.sync.syncNow()
        }
    }
}
