import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// Whose secrets and current values each Mac holds, when someone else's project shares its ID with this person's own.
extension LibrarySyncTests {
    /// The values are in iCloud before the project they're for is on the Mac that fetches them.
    func testASharedProjectArrivesWithTheValuesYouGaveItElsewhere() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac, holder.other])
        let key = try setSecret("mine", in: holder.mac, id)
        let scope = try setCurrentValue("my-session", in: holder.mac, id)
        await sync([holder.mac])

        let new = try SyncTestMac(cloud: holder.home, sharingFrom: cloud)
        defer { new.cleanUp() }
        await new.sync.start()
        await sync([new])

        XCTAssertNotNil(new.library.project(id)?.sharing)
        XCTAssertEqual(try new.storage.secrets.secrets(for: id)[key], "mine", "On a Mac that never had the copy")
        XCTAssertEqual(new.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))

        let repository = try SyncTestMac(cloud: holder.home, sharingFrom: cloud)
        defer { repository.cleanUp() }
        _ = try copyProject(id, to: repository, in: "Repo")
        await repository.sync.start()
        await sync([repository])
        XCTAssertNil(repository.library.project(id)?.sharing)
        try repository.lifecycle.deleteProject(id)
        await sync([repository])

        XCTAssertNotNil(repository.library.project(id)?.sharing)
        XCTAssertEqual(try repository.storage.secrets.secrets(for: id)[key], "mine", "On one whose copy didn't sync")
        XCTAssertEqual(repository.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))
    }

    /// The other Mac still holds the copy, with values both had for it, when the shared project gets its own.
    func testValuesGivenToTheSharedProjectOutliveYourCopy() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (key, scope) = try await giveTheCopyValues(holder)
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac])
        _ = try setSecret("mine", in: holder.mac, id)
        _ = try setCurrentValue("my-session", in: holder.mac, id)
        await sync([holder.mac])

        await sync([holder.other, holder.mac])

        let new = try SyncTestMac(cloud: holder.home, sharingFrom: cloud)
        defer { new.cleanUp() }
        await new.sync.start()
        await sync([new])
        for (name, mac) in [("deleted", holder.mac), ("other", holder.other), ("new", new)] {
            XCTAssertNotNil(mac.library.project(id)?.sharing, name)
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine", name)
            XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")), name)
        }
    }

    /// The other Mac sent what it still had of the copy's, and this one hears of its own deletion only as it sends.
    func testASecretGivenToTheSharedProjectOutlivesWhatYourOtherMacHadLeft() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (key, _) = try await giveTheCopyValues(holder)
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac], times: 1)
        await sync([holder.other], times: 2)
        holder.mac.tick(60)
        _ = try setSecret("mine", in: holder.mac, id)

        await sync([holder.mac, holder.other])

        for mac in [holder.mac, holder.other] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine")
        }
    }

    /// This Mac hears of its own deletion while the secret waits to be sent.
    func testASecretWaitingAsYourCopyGoesKeepsItsTime() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        _ = try await giveTheCopyValues(holder)
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac], times: 1)
        _ = try setSecret("mine", in: holder.mac, id)
        let edited = holder.home.clock

        await sync([holder.mac], times: 1)

        let environment = try XCTUnwrap(holder.mac.library.document(id)).defaultEnvironment.id
        XCTAssertEqual(holder.home.record(LibraryRecordCoder.secretsRecordID(id, environment))?.editedAt, edited)
    }

    /// Nothing dates what either Mac sends once iCloud was busy as the copy was to go, and Reqling quit. A clock running
    /// behind would make what the other had left the later of the two.
    func testWhatYourOtherMacHadLeftLosesWhateverItsClockSays() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (key, _) = try await giveTheCopyValues(holder)
        holder.other.clockOffset = -2
        _ = try setSecret("copy's, edited", in: holder.other, id)
        await sync([holder.other, holder.mac])
        holder.home.zoneDeletionFailure = "Busy"
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac], times: 1)
        _ = try setSecret("mine", in: holder.mac, id)
        await sync([holder.mac], times: 1)
        holder.home.zoneDeletionFailure = nil
        await holder.mac.restart()

        await sync([holder.mac, holder.other])

        for mac in [holder.mac, holder.other] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine")
        }
    }

    /// The shared project's equals what the two Macs agreed on for the copy, and the other Mac changed the copy's since.
    func testASecretLikeYourCopysOutlivesAnEditToTheCopy() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (key, _) = try await giveTheCopyValues(holder)
        _ = try setSecret("edited", in: holder.other, id)
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac], times: 1)
        _ = try setSecret("copy's", in: holder.mac, id)
        await sync([holder.mac])

        await sync([holder.other, holder.mac])

        for mac in [holder.mac, holder.other] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "copy's")
        }
    }

    /// The shared project already has a value in iCloud, of its own, when it arrives on the Mac that removed the copy.
    func testYourMacsAgreeOnTheSharedProjectsValuesWhereACopyWasRemoved() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (_, scope) = try await giveTheCopyValues(holder)
        holder.other.lifecycle.removeProject(id)
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac], times: 1)
        holder.mac.library.currentValues.apply(["region": .value(TemplateVariable(value: "eu"))], in: scope)
        await sync([holder.mac])

        await sync([holder.other])
        await holder.other.restart()
        await sync([holder.other, holder.mac])

        XCTAssertNotNil(holder.other.library.project(id)?.sharing)
        let values = holder.mac.library.currentValues.values(in: scope)
        XCTAssertEqual(values["region"], .value(TemplateVariable(value: "eu")))
        XCTAssertEqual(holder.other.library.currentValues.values(in: scope), values)
        XCTAssertEqual(try holder.other.storage.secrets.secrets(for: id), try holder.mac.storage.secrets.secrets(for: id))
    }

    func testLosingTheSharedProjectLeavesTheValuesOfTheCopyYouRemovedInICloud() async throws {
        for deletes in [false, true] {
            let holder = try await makeCopyHolder()
            defer { holder.cleanUp() }
            let id = holder.id
            _ = try await giveTheCopyValues(holder)
            holder.mac.lifecycle.removeProject(id)
            await sync([holder.mac])
            XCTAssertNotNil(holder.mac.library.project(id)?.sharing)

            if deletes {
                try holder.mac.lifecycle.deleteProject(id)
            } else {
                cloud.stopSharing(.project(id))
            }
            await sync([holder.mac])

            XCTAssertNil(holder.mac.library.project(id))
            XCTAssertTrue(holder.home.zones.contains(.personal(id)), deletes ? "Deleted here" : "No longer shared")
        }
    }

    func testLosingAProjectWithYourCopysIDLeavesTheCopysValuesInICloud() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        _ = try await giveTheCopyValues(holder)

        cloud.stopSharing(.project(holder.id))
        await sync([holder.mac])

        XCTAssertNotNil(holder.mac.library.project(holder.id))
        XCTAssertTrue(holder.home.zones.contains(.personal(holder.id)))
    }

    /// The other Mac removed its copy from Reqling, so it uses the shared project while the copy still syncs.
    func testAMacThatRemovedYourCopyTakesTheSharedProjectsValuesOnceItsGone() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (key, scope) = try await giveTheCopyValues(holder)
        holder.other.lifecycle.removeProject(id)
        for _ in 0..<2 {
            await holder.other.restart()
            await sync([holder.other])
        }
        XCTAssertNotNil(holder.other.library.project(id)?.sharing)
        _ = try setCurrentValue("other's", in: holder.other, id)
        try holder.other.library.mutate(id) { $0.name = "Edited" }
        await sync([holder.other, holder.mac])
        XCTAssertEqual(holder.other.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "other's")))
        await holder.other.restart()
        await sync([holder.other, holder.mac])
        XCTAssertEqual(holder.mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "copy-session")))
        XCTAssertEqual(holder.other.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "other's")))

        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac])
        _ = try setSecret("mine", in: holder.mac, id)
        _ = try setCurrentValue("my-session", in: holder.mac, id)
        await sync([holder.mac])
        await sync([holder.other, holder.mac])

        for (name, mac) in [("deleted", holder.mac), ("removed", holder.other)] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine", name)
            XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")), name)
        }
    }

    /// A copy in a repository never synced, and one gone from iCloud before the shared project arrived no longer does.
    func testValuesForASharedProjectSyncWhereACopyThatDoesntWasRemoved() async throws {
        for folder in ["Repo", "Projects"] {
            let holder = try await makeCopyHolder(in: folder)
            defer { holder.cleanUp() }
            let id = holder.id
            let (mac, other) = folder == "Repo" ? (holder.mac, holder.other) : (holder.other, holder.mac)
            mac.lifecycle.removeProject(id)
            if folder == "Projects" {
                try other.lifecycle.deleteProject(id)
                await sync([other, mac])
            }
            await mac.restart()
            await sync([mac])
            XCTAssertNotNil(mac.library.project(id)?.sharing, folder)

            for (sender, receiver) in [(mac, other), (other, mac)] {
                let value = sender === mac ? "mine" : "changed"
                let scope = try setCurrentValue(value, in: sender, id)
                await sync([sender, receiver])
                XCTAssertEqual(receiver.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: value)), folder)
            }
        }
    }

    /// Compared with what the two Macs agreed on for the copy, one iCloud lacks would read as deleted there.
    func testAValueLikeYourCopysOutlivesIt() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        let (_, scope) = try await giveTheCopyValues(holder)
        holder.other.lifecycle.removeProject(id)
        for _ in 0..<2 {
            await holder.other.restart()
            await sync([holder.other])
        }
        XCTAssertNotNil(holder.other.library.project(id)?.sharing)
        _ = try setCurrentValue("copy-session", in: holder.other, id)
        await sync([holder.other])

        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac])
        holder.mac.library.currentValues.apply(["region": .value(TemplateVariable(value: "eu"))], in: scope)
        await sync([holder.mac])
        await sync([holder.other, holder.mac])

        for mac in [holder.mac, holder.other] {
            let values = mac.library.currentValues.values(in: scope)
            XCTAssertEqual(values["session"], .value(TemplateVariable(value: "copy-session")))
            XCTAssertEqual(values["region"], .value(TemplateVariable(value: "eu")))
        }
    }

    /// Else it could take the values given to the shared project between its fetch and that deletion.
    func testAMacThatHearsOfYourDeletionLeavesTheValuesZoneAlone() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        _ = try await giveTheCopyValues(holder)

        try holder.mac.lifecycle.deleteProject(holder.id)
        await sync([holder.mac, holder.other])

        XCTAssertEqual(holder.home.zoneLog.map(\.zone).filter { $0 == .personal(holder.id) }.count, 1)
    }

    /// The other Mac hears that the values went before it hears that the share did.
    func testLeavingASharedProjectLeavesNoneOfYourValuesBehind() async throws {
        let (participant, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer {
            participant.cleanUp()
            other.cleanUp()
        }
        await other.sync.start()
        let id = try await share(with: participant)
        await sync([other])
        _ = try setSecret("mine", in: participant, id)
        await sync([participant, other])
        XCTAssertTrue(home.zones.contains(.personal(id)))

        try participant.lifecycle.deleteProject(id)
        await sync([participant, other])

        XCTAssertFalse(home.zones.contains(.personal(id)))
        XCTAssertEqual(try participant.storage.secrets.secrets(for: id), [:])
        XCTAssertEqual(other.storage.trashedNames(), ["API.reqling"])
    }

    /// Gives the copy a secret and a current value on both Macs, and returns the secret's key and the value's scope.
    func giveTheCopyValues(_ holder: CopyHolder) async throws -> (String, CurrentValueScope) {
        let key = try setSecret("copy's", in: holder.mac, holder.id)
        let scope = try setCurrentValue("copy-session", in: holder.mac, holder.id)
        await sync([holder.mac, holder.other])
        XCTAssertEqual(try holder.other.storage.secrets.secrets(for: holder.id)[key], "copy's")
        XCTAssertEqual(holder.other.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "copy-session")))
        return (key, scope)
    }

    /// Stores a current value named `session` for the project's Default environment, and returns its scope.
    func setCurrentValue(_ value: String, in mac: SyncTestMac, _ id: ProjectID) throws -> CurrentValueScope {
        let scope = CurrentValueScope.environment(id, try XCTUnwrap(mac.library.document(id)).defaultEnvironment.id)
        mac.library.currentValues.apply(["session": .value(TemplateVariable(value: value))], in: scope)
        return scope
    }

    /// Sets the project's secret variable, and returns its key.
    func setSecret(_ value: String, in mac: SyncTestMac, _ id: ProjectID) throws -> String {
        let environment = try XCTUnwrap(mac.library.document(id)).defaultEnvironment
        let key = SecretKey.variable(try XCTUnwrap(environment.variables.first(where: \.isSecret)).id, in: environment.id)
        try mac.library.setSecretValues([key: value], in: id)
        return key
    }
}
