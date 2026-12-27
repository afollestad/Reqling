import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// Someone else's project shared with a person who removed one of their own with its ID, whose folder and values are
/// still kept.
extension LibrarySyncTests {
    /// The removed one's folder waits for Add Project Folder, and none of its values may reach the other person's servers.
    func testASharedProjectArrivesBesideTheOneYouRemovedAndTakesNothingOfIts() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let (mac, id) = (holder.mac, holder.id)
        let own = try XCTUnwrap(mac.library.project(id))
        let environment = try XCTUnwrap(own.document).defaultEnvironment
        let token = try XCTUnwrap(environment.variables.first(where: \.isSecret))
        try mac.library.mutate(id) { $0.name = "Mine" }
        try mac.library.setSecretValues([SecretKey.variable(token.id, in: environment.id): "my-secret"], in: id)
        let scope = try setCurrentValue("my-session", in: mac, id)
        let request = try XCTUnwrap(request(in: mac, id))
        guard case .local(let file) = mac.workspace.addLocalPath("/tmp/mine.txt", for: .binaryBody(request.id), in: id) else {
            return XCTFail("The file isn't kept on this Mac")
        }
        await sync([mac])

        mac.lifecycle.removeProject(id)
        await sync([mac])

        let shared = try XCTUnwrap(mac.library.project(id))
        XCTAssertNotNil(shared.sharing)
        XCTAssertNotEqual(shared.url.standardizedFileURL, own.url.standardizedFileURL)
        XCTAssertEqual(try ProjectReader(root: own.url).read().document.name, "Mine")
        func assertHoldsNoneOfTheirs(_ when: String) throws {
            let held = try XCTUnwrap(mac.library.document(id)).defaultEnvironment.variables.filter(\.isSecret).map(\.value)
            XCTAssertEqual(held, [""], when)
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id), [:], when)
            XCTAssertEqual(mac.library.currentValues.storedValues(in: scope), [:], when)
            XCTAssertNil(mac.workspace.localPath(file, in: id), when)
        }
        try assertHoldsNoneOfTheirs("arriving")
        try mac.library.mutate(id) { $0.items = [] }
        await sync([mac])
        try assertHoldsNoneOfTheirs("after an edit")
        await mac.restart()
        await sync([mac])
        try assertHoldsNoneOfTheirs("after reopening")

        await sync([holder.other])
        let otherCopy = try XCTUnwrap(holder.other.library.document(id))
        XCTAssertEqual(otherCopy.name, "Mine", "Removing it here leaves it on the other Mac")
        XCTAssertEqual(otherCopy.defaultEnvironment.variables.filter(\.isSecret).map(\.value), ["my-secret"])

        cloud.stopSharing(.project(id))
        await sync([mac])
        XCTAssertNil(mac.library.project(id))
        try mac.lifecycle.addProjectFolder(own.url)
        await sync([mac])
        XCTAssertNil(mac.library.project(id)?.sharing)
        let returned = try XCTUnwrap(mac.library.document(id)).defaultEnvironment.variables.filter(\.isSecret).map(\.value)
        XCTAssertEqual(returned, ["my-secret"], "iCloud kept them")
        XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))
    }

    /// Sync Now sends again what failed, by its record's name, which both projects' requests share.
    func testAnEditOfASharedProjectThatFailedNeverSendsYourOwnInstead() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let (mac, id) = (holder.mac, holder.id)
        let own = try XCTUnwrap(mac.library.project(id)).url
        let requestID = try XCTUnwrap(request(in: mac, id)).id
        try mac.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Private" } }
        await sync([mac])
        mac.lifecycle.removeProject(id)
        await sync([mac])
        cloud.saveFailure = "Full"
        try mac.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Edit" } }
        await sync([mac], times: 1)
        cloud.saveFailure = nil

        mac.lifecycle.removeProject(id)
        try mac.lifecycle.addProjectFolder(own)
        await sync([mac])
        await mac.sync.syncNow(retryingFailures: true)
        await sync([macA])

        XCTAssertEqual(request(in: mac, id)?.name, "Private")
        XCTAssertEqual(request(in: macA, id)?.name, "List users")
    }

    func testAnEditOfYourOwnProjectThatFailedNeverSendsTheSharedOnesInstead() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let (mac, id) = (holder.mac, holder.id)
        let requestID = try XCTUnwrap(request(in: mac, id)).id
        holder.home.saveFailure = "Full"
        try mac.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Edit" } }
        let scope = try setCurrentValue("mine", in: mac, id)
        await sync([mac], times: 1)
        holder.home.saveFailure = nil

        mac.lifecycle.removeProject(id)
        await sync([mac])
        XCTAssertNotNil(mac.library.project(id)?.sharing)
        try mac.library.mutate(id) { try $0.updateRequest(requestID) { $0.name = "Theirs" } }
        _ = try setCurrentValue("theirs", in: mac, id)
        await mac.sync.syncNow(retryingFailures: true)
        await sync([holder.other])

        XCTAssertEqual(request(in: holder.other, id)?.name, "List users")
        XCTAssertEqual(holder.other.library.currentValues.values(in: scope), [:])
    }

    /// Earlier versions kept a removed project's values without noting whose they were.
    func testValuesAnEarlierVersionKeptNeverReachASharedProject() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let (_, scope) = try await giveTheCopyValues(holder)
        holder.mac.lifecycle.removeProject(holder.id)
        holder.mac.workspace.updateProject(holder.id) { $0.isKeptForOwn = false }
        await sync([holder.mac])

        XCTAssertNotNil(holder.mac.library.project(holder.id)?.sharing)
        XCTAssertTrue(try holder.mac.storage.secrets.secrets(for: holder.id).values.allSatisfy(\.isEmpty))
        XCTAssertTrue(holder.mac.library.currentValues.values(in: scope).isEmpty)
    }

    /// Two people's projects have one ID and a folder each, so which one is listed decides whom its contents go to. Theirs
    /// never synced while the shared one was here.
    func testYourRemovedProjectAddedBackIsYoursAgain() async throws {
        for deletes in [false, true] {
            let copy = try await makeRemovedCopy(named: "Copy")
            let (mac, id) = (copy.mac, copy.id)
            defer { mac.cleanUp() }
            let shared = try XCTUnwrap(mac.library.project(id)).url
            // As a version that noted no folder left it.
            mac.sync.sharedSync?.store?.update { $0.folders = [:] }
            await mac.restart()
            mac.lifecycle.removeProject(id)

            try mac.lifecycle.addProjectFolder(copy.folder)
            await sync([mac, macA])

            XCTAssertNil(mac.library.project(id)?.sharing)
            XCTAssertEqual(mac.library.document(id)?.name, "Mine")
            XCTAssertEqual(macA.library.document(id)?.name, "API")
            XCTAssertEqual(request(in: macA, id)?.name, "List users")

            if deletes {
                try mac.lifecycle.deleteProject(id)
            } else {
                mac.lifecycle.removeProject(id)
            }
            await sync([mac])
            XCTAssertNil(mac.library.project(id), "The shared one was removed too")

            try mac.lifecycle.addProjectFolder(shared)
            await sync([mac])
            XCTAssertNotNil(mac.library.project(id)?.sharing)
            XCTAssertEqual(mac.library.document(id)?.name, "API")
        }
    }

    /// Its values are kept under the ID both have, and nothing but its removal says whose they are.
    func testASharedProjectAddedBackTakesNothingOfYoursRemovedSince() async throws {
        for whileOff in [false, true] {
            let copy = try await makeRemovedCopy(named: "Copy")
            let (mac, id) = (copy.mac, copy.id)
            defer { mac.cleanUp() }
            let shared = try XCTUnwrap(mac.library.project(id)).url
            mac.lifecycle.removeProject(id)
            if whileOff {
                mac.sync.stop()
            }
            try mac.lifecycle.addProjectFolder(copy.folder)
            _ = try setSecret("my-secret", in: mac, id)
            let scope = try setCurrentValue("my-session", in: mac, id)
            mac.lifecycle.removeProject(id)

            try mac.lifecycle.addProjectFolder(shared)
            if whileOff {
                await mac.sync.start()
            }

            func assertHoldsNoneOfYours(_ when: String) throws {
                let label = "\(when), while \(whileOff ? "off" : "on")"
                XCTAssertNotNil(mac.library.project(id)?.sharing, label)
                let held = try XCTUnwrap(mac.library.document(id)).defaultEnvironment.variables.filter(\.isSecret).map(\.value)
                XCTAssertEqual(held, [""], label)
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id), [:], label)
                XCTAssertEqual(mac.library.currentValues.storedValues(in: scope), [:], label)
            }
            try assertHoldsNoneOfYours("at once")
            await sync([mac])
            try assertHoldsNoneOfYours("after syncing")
        }
    }

    /// Nothing tells sync that the one it knows was removed, as the list holds one with its ID.
    func testSwappingYourProjectForTheSharedOneWhileOffKeepsTheirValuesApart() async throws {
        for deletes in [false, true] {
            let holder = try await makeCopyHolder()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            let own = try XCTUnwrap(mac.library.project(id)).url
            let (key, scope) = try await giveTheCopyValues(holder)
            mac.lifecycle.removeProject(id)
            await sync([mac])
            let shared = try XCTUnwrap(mac.library.project(id)).url
            mac.lifecycle.removeProject(id)
            try mac.lifecycle.addProjectFolder(own)
            await sync([mac, other])

            mac.sync.stop()
            if deletes {
                try mac.lifecycle.deleteProject(id)
            } else {
                mac.lifecycle.removeProject(id)
            }
            try mac.lifecycle.addProjectFolder(shared)
            await mac.sync.start()
            await sync([mac, other])

            let label = deletes ? "deleted" : "removed"
            XCTAssertNotNil(mac.library.project(id)?.sharing, label)
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id), [:], label)
            XCTAssertEqual(mac.library.currentValues.storedValues(in: scope), [:], label)
            _ = try setSecret("for theirs", in: mac, id)
            await sync([mac, other])
            XCTAssertNil(other.library.project(id)?.sharing, label)
            XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "copy's", label)
            XCTAssertEqual(other.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "copy-session")), label)
            if !deletes {
                mac.lifecycle.removeProject(id)
                try mac.lifecycle.addProjectFolder(own)
                await sync([mac])
                XCTAssertFalse(mac.sync.issues.contains { $0.hasPrefix("Some secret values") }, "Nothing waits for the values dropped here")
            }
        }
    }

    func testSwappingTheSharedProjectForYoursWhileOffCountsItAsRemoved() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let (mac, id) = (holder.mac, holder.id)
        let own = try XCTUnwrap(mac.library.project(id)).url
        mac.lifecycle.removeProject(id)
        await sync([mac])
        let shared = try XCTUnwrap(mac.library.project(id)).url
        func swapWhileOff(for folder: URL) async throws {
            mac.sync.stop()
            mac.lifecycle.removeProject(id)
            try mac.lifecycle.addProjectFolder(folder)
            await mac.sync.start()
            await sync([mac])
        }

        try await swapWhileOff(for: own)
        XCTAssertNil(mac.library.project(id)?.sharing)
        let request = try XCTUnwrap(request(in: macA, id))
        try macA.library.mutate(id) { try $0.updateRequest(request.id) { $0.name = "Edited since" } }
        await sync([macA, mac])
        try await swapWhileOff(for: shared)
        XCTAssertNotNil(mac.library.project(id)?.sharing)
        XCTAssertEqual(self.request(in: mac, id)?.name, "Edited since")

        try await swapWhileOff(for: own)
        try mac.lifecycle.deleteProject(id)
        await sync([mac])
        await mac.restart()
        await sync([mac])
        XCTAssertNil(mac.library.project(id))
    }

    func testASharedProjectsFolderRenamedOrRestoredWhileRemovedIsStillShared() async throws {
        let (participant, home) = try await makeParticipant()
        defer { participant.cleanUp() }
        let id = try await share(with: participant)
        let request = try XCTUnwrap(request(in: macA, id))

        for isRestored in [false, true] {
            let folder = try XCTUnwrap(participant.library.project(id)).url
            let moved = folder.deletingLastPathComponent().appendingPathComponent(isRestored ? "Copy.reqling" : "Renamed.reqling", isDirectory: true)
            participant.lifecycle.removeProject(id)
            if isRestored {
                try FileManager.default.copyItem(at: folder, to: moved)
                try FileManager.default.removeItem(at: folder)
                try FileManager.default.moveItem(at: moved, to: folder)
            } else {
                try FileManager.default.moveItem(at: folder, to: moved)
            }
            try participant.lifecycle.addProjectFolder(isRestored ? folder : moved)
            let name = "Edited since, \(isRestored ? "restored" : "renamed")"
            try macA.library.mutate(id) { try $0.updateRequest(request.id) { $0.name = name } }
            await sync([macA, participant])

            XCTAssertNotNil(participant.library.project(id)?.sharing, name)
            XCTAssertEqual(self.request(in: participant, id)?.name, name)
            XCTAssertFalse(home.zones.contains(.project(id)), "It never goes up as theirs: \(name)")
        }
    }

    /// The name alone would send its contents to the other person.
    func testYourOwnFolderUnderTheSharedOnesNameIsStillYours() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let (mac, id) = (holder.mac, holder.id)
        let own = try XCTUnwrap(mac.library.project(id)).url
        try mac.library.mutate(id) { $0.name = "Mine" }
        await sync([mac])
        mac.lifecycle.removeProject(id)
        await sync([mac])
        let shared = try XCTUnwrap(mac.library.project(id)).url
        mac.lifecycle.removeProject(id)
        try FileManager.default.moveItem(at: shared, to: shared.deletingLastPathComponent().appendingPathComponent("Theirs.reqling"))
        try FileManager.default.moveItem(at: own, to: shared)

        try mac.lifecycle.addProjectFolder(shared)
        await sync([mac, macA])

        XCTAssertNil(mac.library.project(id)?.sharing)
        XCTAssertEqual(mac.library.document(id)?.name, "Mine")
        XCTAssertEqual(macA.library.document(id)?.name, "API")
    }

    func testASharedProjectAddedFromElsewhereUnderYoursNameLeavesYoursYours() async throws {
        let copy = try await makeRemovedCopy(named: "Copy")
        let (mac, id) = (copy.mac, copy.id)
        defer { mac.cleanUp() }
        let shared = try XCTUnwrap(mac.library.project(id)).url
        let moved = mac.storage.directory.file("Repo/\(copy.folder.lastPathComponent)")
        try FileManager.default.createDirectory(at: moved.deletingLastPathComponent(), withIntermediateDirectories: true)
        mac.lifecycle.removeProject(id)
        try FileManager.default.moveItem(at: shared, to: moved)
        try mac.lifecycle.addProjectFolder(moved)
        XCTAssertNotNil(mac.library.project(id)?.sharing)
        mac.lifecycle.removeProject(id)

        try mac.lifecycle.addProjectFolder(copy.folder)
        await sync([mac, macA])

        XCTAssertNil(mac.library.project(id)?.sharing)
        XCTAssertEqual(request(in: macA, id)?.name, "List users")
    }

    /// As one restored from a backup before sync was turned on.
    func testYourOwnProjectArrivesInTheFolderItHasHere() async throws {
        let id = try await shareProject()
        let mac = try SyncTestMac(cloud: cloud)
        defer { mac.cleanUp() }
        let folder = try copyProject(id, to: mac, in: "Projects", named: "Restored")
        mac.lifecycle.removeProject(id)

        await mac.sync.start()
        await sync([mac])

        XCTAssertEqual(try XCTUnwrap(mac.library.project(id)).url.standardizedFileURL, folder.standardizedFileURL)
    }

    /// Several names, since the folder's order in the projects folder is the file system's.
    func testAListThatCouldntBeReadBringsBackTheSharedProjectNotYours() async throws {
        for (name, isFolderThere) in [("Copy", true), ("Mine", true), ("1", true), ("Copy", false)] {
            let copy = try await makeRemovedCopy(named: name)
            let (mac, id) = (copy.mac, copy.id)
            defer { mac.cleanUp() }
            let folder = try XCTUnwrap(mac.library.project(id)).url
            mac.sync.stop()
            mac.lifecycle.removeProject(id)
            if !isFolderThere {
                try FileManager.default.removeItem(at: folder)
            }
            mac.library.registryWasSetAside = true

            await mac.sync.start()
            await sync([mac, macA])

            let project = try XCTUnwrap(mac.library.project(id))
            XCTAssertNotNil(project.sharing, name)
            XCTAssertEqual(project.url.standardizedFileURL, folder.standardizedFileURL, name)
            XCTAssertEqual(request(in: mac, id)?.name, "List users", name)
            XCTAssertEqual(request(in: macA, id)?.name, "List users", name)
            XCTAssertEqual(try ProjectReader(root: copy.folder).read().document.name, "Mine", name)
        }
    }

    /// The values arrive first, under an ID this Mac doesn't list yet, as a removed project's are kept.
    func testAnotherOfYourMacsTakesTheValuesYouGaveASharedProject() async throws {
        let (participant, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer {
            participant.cleanUp()
            other.cleanUp()
        }
        await other.sync.start()
        let id = try await share(with: participant)
        let key = try setSecret("mine", in: participant, id)
        let scope = try setCurrentValue("my-session", in: participant, id)
        await sync([participant])

        await sync([other], times: 1)

        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "mine")
        XCTAssertEqual(other.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))
    }

    /// Listed without its sharing while sync is off, it's taken for one of this person's own the second time, so what's
    /// kept here goes.
    func testASharedProjectRemovedTwiceWhileOffGetsItsValuesBackFromICloud() async throws {
        let (participant, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer {
            participant.cleanUp()
            other.cleanUp()
        }
        await other.sync.start()
        let id = try await share(with: participant)
        let key = try setSecret("mine", in: participant, id)
        let scope = try setCurrentValue("my-session", in: participant, id)
        await sync([participant, other])
        let folder = try XCTUnwrap(participant.library.project(id)).url
        participant.sync.stop()
        for _ in 0..<2 {
            participant.lifecycle.removeProject(id)
            try participant.lifecycle.addProjectFolder(folder)
        }

        await participant.sync.start()
        await sync([participant, other])

        for mac in [participant, other] {
            XCTAssertNotNil(mac.library.project(id)?.sharing)
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine")
            XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))
        }
    }

    /// What this person gave the shared project is its own, wherever its folder went.
    func testASharedProjectThatFellOffTheListKeepsWhatYouGaveIt() async throws {
        for isFolderThere in [true, false] {
            let (participant, _) = try await makeParticipant()
            defer { participant.cleanUp() }
            let id = try await share(with: participant)
            let environment = try XCTUnwrap(participant.library.document(id)).defaultEnvironment
            let token = try XCTUnwrap(environment.variables.first(where: \.isSecret))
            let folder = try XCTUnwrap(participant.library.project(id)).url
            participant.sync.stop()
            try participant.library.setSecretValues([SecretKey.variable(token.id, in: environment.id): "mine"], in: id)
            participant.lifecycle.removeProject(id)
            if !isFolderThere {
                try FileManager.default.removeItem(at: folder)
            }
            participant.library.registryWasSetAside = true

            await participant.sync.start()
            await sync([participant])

            let project = try XCTUnwrap(participant.library.project(id))
            XCTAssertNotNil(project.sharing)
            XCTAssertEqual(project.url.standardizedFileURL, folder.standardizedFileURL)
            XCTAssertEqual(project.document?.defaultEnvironment.variables.filter(\.isSecret).map(\.value), ["mine"])
        }
    }

    private struct RemovedCopy {
        let mac: SyncTestMac
        let id: ProjectID
        let folder: URL
    }

    /// A participant's Mac with the shared project, beside the kept folder of one of their own with its ID, removed before
    /// they turned sync on.
    private func makeRemovedCopy(named name: String) async throws -> RemovedCopy {
        let (mac, _) = try await makeParticipant()
        mac.sync.stop()
        let id = try await shareProject()
        let folder = try copyProject(id, to: mac, in: "Projects", named: name)
        try mac.library.mutate(id) { $0.name = "Mine" }
        let request = try XCTUnwrap(request(in: mac, id))
        try mac.library.mutate(id) { try $0.updateRequest(request.id) { $0.name = "Private" } }
        mac.lifecycle.removeProject(id)
        cloud.share(.project(id), with: Self.participantAccount)
        await mac.sync.start()
        await sync([mac])
        XCTAssertNotNil(mac.library.project(id)?.sharing)
        return RemovedCopy(mac: mac, id: id, folder: folder)
    }
}
