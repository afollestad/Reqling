import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// What stays here of someone else's project once this person can't reach it, beside one of their own with its ID that they
/// removed from this Mac, which iCloud and `other` still hold.
extension LibrarySyncTests {
    func testRemovingALeftoverTiesNothingOfYoursToTheProjectSharedAgain() async throws {
        for change in LeftoverChange.allCases {
            let (holder, _) = try await makeLeftover()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            try await make(change, to: holder)

            mac.lifecycle.removeProject(id)
            if change == .stoppingSync {
                await mac.sync.start()
            }
            cloud.share(.project(id), with: Self.participantAccount)
            await sync([mac])

            XCTAssertNotNil(mac.library.project(id)?.sharing, "\(change)")
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id), [:], "\(change)")
            let key = try setSecret("for theirs", in: mac, id)
            await sync([mac, other])
            XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "copy's", "\(change)")
        }
    }

    func testDeletingALeftoverLeavesYourOwnToAddBack() async throws {
        for change in LeftoverChange.allCases {
            let (holder, folder) = try await makeLeftover()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            try await make(change, to: holder)

            try mac.lifecycle.deleteProject(id)
            if change == .stoppingSync {
                await mac.sync.start()
            }
            await sync([mac, other])
            XCTAssertNotNil(other.library.project(id), "\(change)")
            try mac.lifecycle.addProjectFolder(folder)
            await sync([mac, other])

            XCTAssertTrue(mac.sync.syncs(id), "\(change)")
            XCTAssertEqual(mac.library.document(id)?.name, "Mine", "\(change)")
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id).values.sorted(), ["copy's"], "\(change)")
        }
    }

    /// Its folder is the only thing that tells the two apart.
    func testALeftoverAddedBackStaysApartFromYourOwn() async throws {
        for isTrashed in [false, true] {
            for whileOff in [false, true] {
                let label = "Trashed: \(isTrashed), while off: \(whileOff)"
                let (holder, _) = try await makeLeftover(losingTrack: !isTrashed)
                defer { holder.cleanUp() }
                let (mac, other, id) = (holder.mac, holder.other, holder.id)
                let mine = try XCTUnwrap(other.library.document(id))
                if whileOff {
                    mac.sync.stop()
                }
                try mac.lifecycle.addProjectFolder(try takeAway(id, from: mac, isTrashed: isTrashed))
                if whileOff {
                    await mac.sync.start()
                }
                await sync([mac, other])

                XCTAssertEqual(mac.library.document(id)?.name, "API", label)
                XCTAssertNil(mac.library.document(id)?.request(try XCTUnwrap(mine.allRequests.first).0.id), label)
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id), [:], label)
                XCTAssertFalse(mac.sync.syncs(id), label)
                XCTAssertTrue(mac.sync.issues.contains { $0.contains("stays on this Mac") }, "\(label): \(mac.sync.issues)")
                try mac.lifecycle.deleteProject(id)
                await sync([mac, other])
                XCTAssertEqual(other.library.document(id), mine, label)
            }
        }
    }

    func testALeftoverSwappedForYourOwnWhileOffStaysApartFromIt() async throws {
        let (holder, folder) = try await makeLeftover(losingTrack: false)
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        try mac.lifecycle.addProjectFolder(folder)
        await sync([mac, other])
        XCTAssertTrue(mac.sync.syncs(id))
        let mine = try XCTUnwrap(other.library.document(id))
        mac.sync.stop()
        mac.lifecycle.removeProject(id)
        try mac.lifecycle.addProjectFolder(try takeAway(id, from: mac, isTrashed: true))

        await mac.sync.start()
        await sync([mac, other])
        XCTAssertEqual(mac.library.document(id)?.name, "API")
        XCTAssertFalse(mac.sync.syncs(id))
        try mac.lifecycle.deleteProject(id)
        await sync([mac, other])

        XCTAssertEqual(other.library.document(id), mine)
    }

    func testASharedProjectPutBackAsYoursSyncsAlsoOnceRemovedAndAddedBack() async throws {
        let (mac, home) = try await makeParticipant()
        defer { mac.cleanUp() }
        let id = try await share(with: mac)
        cloud.stopSharing(.project(id))
        await sync([mac])
        let folder = try takeAway(id, from: mac, isTrashed: true)
        try mac.lifecycle.addProjectFolder(folder)
        await sync([mac])
        XCTAssertTrue(home.zones.contains(.project(id)))

        mac.lifecycle.removeProject(id)
        try mac.lifecycle.addProjectFolder(folder)
        await sync([mac])

        XCTAssertTrue(mac.sync.syncs(id))
    }

    func testASharedProjectRemovedBeforeItsShareEndedIsYoursOnceAddedBack() async throws {
        let (mac, home) = try await makeParticipant()
        defer { mac.cleanUp() }
        let id = try await share(with: mac)
        let folder = try takeAway(id, from: mac, isTrashed: false)
        cloud.stopSharing(.project(id))
        await sync([mac])

        try mac.lifecycle.addProjectFolder(folder)
        await sync([mac])

        XCTAssertTrue(mac.sync.syncs(id))
        XCTAssertTrue(home.zones.contains(.project(id)))
    }

    func testASharedProjectPutBackAsYoursOnTwoMacsSyncsOnBoth() async throws {
        let (mac, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer {
            mac.cleanUp()
            other.cleanUp()
        }
        await other.sync.start()
        let id = try await share(with: mac)
        await sync([other])
        cloud.stopSharing(.project(id))
        await sync([mac, other])
        let folder = try takeAway(id, from: mac, isTrashed: true)
        let otherFolder = try takeAway(id, from: other, isTrashed: true)
        try mac.lifecycle.addProjectFolder(folder)
        await sync([mac, other])
        XCTAssertEqual(other.library.project(id)?.url.lastPathComponent, otherFolder.lastPathComponent)

        try other.library.mutate(id) { $0.name = "Edited" }
        await other.restart()
        await sync([other, mac])

        XCTAssertTrue(other.sync.syncs(id))
        XCTAssertEqual(mac.library.document(id)?.name, "Edited")
    }

    /// Deleting it took its values from there and from iCloud, so the other Mac holds the last ones.
    func testASharedProjectYouDeletedAndPutBackKeepsItsValuesOnYourOtherMac() async throws {
        let (mac, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer {
            mac.cleanUp()
            other.cleanUp()
        }
        await other.sync.start()
        let id = try await share(with: mac)
        await sync([other])
        let key = try setSecret("mine", in: mac, id)
        let scope = try setCurrentValue("session", in: mac, id)
        await sync([mac, other])

        try mac.lifecycle.deleteProject(id)
        await sync([mac, other])
        try mac.lifecycle.addProjectFolder(try takeAway(id, from: mac, isTrashed: true))
        await sync([mac])
        var asked = 0
        other.sync.onLocalChange = { asked += 1 }
        // As iCloud delivers it by itself.
        await other.transport.fetchChanges()
        XCTAssertEqual(asked, 1)
        await sync([other])

        XCTAssertTrue(other.sync.syncs(id))
        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "mine")
        XCTAssertEqual(other.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "session")))
    }

    /// No folder is noted for it, and none can be read.
    func testYourOwnProjectWhoseFolderWasMissingAtLaunchSyncsOnceItsBack() async throws {
        let (mac, _) = try await makeParticipant()
        defer { mac.cleanUp() }
        let id = try mac.lifecycle.createProject(named: "Mine")
        await sync([mac])
        let folder = try XCTUnwrap(mac.library.project(id)).url
        let away = mac.storage.directory.file("Away.reqling")
        try FileManager.default.moveItem(at: folder, to: away)
        mac.library.reload(id)
        await mac.restart()

        try FileManager.default.moveItem(at: away, to: folder)
        mac.library.reload(id)
        await mac.restart()

        XCTAssertTrue(mac.sync.syncs(id))
    }

    private enum LeftoverChange: CaseIterable {
        case none, relaunching, editing, stoppingSync
    }

    private func make(_ change: LeftoverChange, to holder: CopyHolder) async throws {
        switch change {
        case .none: break
        case .relaunching: await holder.mac.restart()
        case .editing: try holder.mac.library.mutate(holder.id) { $0.name = "Edited" }
        case .stoppingSync: holder.mac.sync.stop()
        }
        await sync([holder.mac])
    }

    /// Two Macs whose own project shares nothing but its ID with the shared one, which `mac` then loses, and the folder their
    /// own keeps there. Only finding that the shared one is out of reach, `losingTrack`, leaves its copy listed.
    private func makeLeftover(losingTrack: Bool = true) async throws -> (CopyHolder, URL) {
        let holder = try await makeCopyHolder()
        let (mac, id) = (holder.mac, holder.id)
        try mac.library.mutate(id) { document in
            document.name = "Mine"
            document.items = [.request(RequestItem(name: "Private", kind: .http(HTTPRequestSpec())))]
            document.defaultEnvironment.variables.append(Variable(key: "mine", value: "1"))
        }
        _ = try await giveTheCopyValues(holder)
        let folder = try XCTUnwrap(mac.library.project(id)).url
        mac.lifecycle.removeProject(id)
        await sync([mac])
        XCTAssertNotNil(mac.library.project(id)?.sharing)
        if losingTrack {
            mac.sync.sharedSync?.requestRefetch()
        }
        cloud.stopSharing(.project(id))
        await sync([mac])
        XCTAssertEqual(mac.library.project(id) == nil, !losingTrack)
        XCTAssertNil(mac.library.project(id)?.sharing)
        return (holder, folder)
    }

    /// Takes the shared project from the list, or, `isTrashed`, its folder from the Trash, and returns that folder.
    private func takeAway(_ id: ProjectID, from mac: SyncTestMac, isTrashed: Bool) throws -> URL {
        guard isTrashed else {
            let folder = try XCTUnwrap(mac.library.project(id)).url
            mac.lifecycle.removeProject(id)
            return folder
        }
        let names = try FileManager.default.contentsOfDirectory(atPath: mac.storage.trashDirectory.path)
        let trashed = try XCTUnwrap(names.first { $0.hasSuffix(".reqling") })
        let restored = mac.library.configuration.defaultProjectsDirectory.appendingPathComponent("Put back.reqling")
        try FileManager.default.moveItem(at: mac.storage.trashDirectory.appendingPathComponent(trashed), to: restored)
        return restored
    }
}
