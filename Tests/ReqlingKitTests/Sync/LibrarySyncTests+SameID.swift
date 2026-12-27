import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// Someone else's project shared with a person who has one of their own with its ID, as a copy of its folder does.
extension LibrarySyncTests {
    /// Mac A's project, copied to `mac`, where it's listed as that person's own.
    func copyProject(_ id: ProjectID, to mac: SyncTestMac, in folder: String, named name: String = "Copy") throws -> URL {
        let copy = mac.storage.directory.file("\(folder)/\(name).reqling")
        try FileManager.default.createDirectory(at: copy.deletingLastPathComponent(), withIntermediateDirectories: true)
        try FileManager.default.copyItem(at: try XCTUnwrap(macA.library.project(id)).url, to: copy)
        try mac.lifecycle.addProjectFolder(copy)
        return copy
    }

    /// A participant's two Macs, once `mac` holds a copy of their own of the project now shared with them, and `other`
    /// has synced it.
    struct CopyHolder {
        let mac: SyncTestMac
        let other: SyncTestMac
        let home: SyncTestCloud
        let id: ProjectID

        @MainActor
        func cleanUp() {
            mac.cleanUp()
            other.cleanUp()
        }
    }

    func makeCopyHolder(in folder: String = "Projects") async throws -> CopyHolder {
        let (mac, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        await other.sync.start()
        let id = try await shareProject()
        _ = try copyProject(id, to: mac, in: folder)
        await sync([mac, other], times: 1)
        cloud.share(.project(id), with: Self.participantAccount)
        await sync([mac, other], times: 1)
        XCTAssertNotNil(mac.library.project(id))
        XCTAssertNil(mac.library.project(id)?.sharing)
        return CopyHolder(mac: mac, other: other, home: home, id: id)
    }

    func sync(_ macs: [SyncTestMac], times: Int = 3) async {
        for _ in 0..<times {
            for mac in macs {
                mac.tick(120)
                await mac.sync.syncNow()
            }
        }
    }

    func testDeletingYourOwnCopyLetsTheSharedProjectArrive() async throws {
        for folder in ["Projects", "Repo"] {
            let holder = try await makeCopyHolder(in: folder)
            defer { holder.cleanUp() }
            let id = holder.id
            let syncs = folder == "Projects"
            XCTAssertEqual(holder.home.zones.contains(.project(id)), syncs, "Only a copy in Reqling's folder syncs")

            try holder.mac.lifecycle.deleteProject(id)
            await sync([holder.mac, holder.other])

            XCTAssertNotNil(cloud.shares[.project(id)]?[Self.participantAccount], folder)
            for mac in [holder.mac, holder.other] {
                XCTAssertNotNil(mac.library.project(id)?.sharing, folder)
                XCTAssertEqual(mac.library.document(id)?.name, "API", folder)
            }
            XCTAssertFalse(holder.home.zones.contains(.project(id)), folder)
            XCTAssertEqual(holder.mac.storage.trashedNames(), ["Copy.reqling"])
            XCTAssertEqual(holder.other.storage.trashedNames(), syncs ? ["API.reqling"] : [])
        }
    }

    /// The other Mac still holds the copy when the shared project is edited, and given values, on the one that deleted it.
    func testUsingTheSharedProjectLeavesYourDeletionStanding() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac])

        try holder.mac.library.mutate(id) { $0.items = [] }
        let key = try setSecret("mine", in: holder.mac, id)
        XCTAssertEqual(holder.mac.sync.store?.state.needsRefetch, false, "It didn't just come back")
        await sync([holder.mac])
        await sync([holder.other, holder.mac])

        XCTAssertEqual(holder.other.storage.trashedNames(), ["API.reqling"])
        for mac in [holder.mac, holder.other] {
            XCTAssertNotNil(mac.library.project(id)?.sharing)
            XCTAssertEqual(mac.library.document(id)?.items, [])
            XCTAssertEqual(try mac.storage.secrets.secrets(for: .project(id))[key], "mine")
        }

        try holder.other.library.setSecretValues([key: "changed"], in: id)
        await sync([holder.other, holder.mac])

        XCTAssertEqual(try holder.mac.storage.secrets.secrets(for: .project(id))[key], "changed")
    }

    func testAddingTheSharedProjectBackLeavesYourDeletionStanding() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        try holder.mac.lifecycle.deleteProject(holder.id)
        await sync([holder.mac])
        let folder = try XCTUnwrap(holder.mac.library.project(holder.id)).url
        holder.mac.lifecycle.removeProject(holder.id)
        await sync([holder.mac])
        try holder.mac.lifecycle.addProjectFolder(folder)
        await sync([holder.mac])

        await sync([holder.other])

        XCTAssertEqual(holder.other.storage.trashedNames(), ["API.reqling"])
        for mac in [holder.mac, holder.other] {
            XCTAssertNotNil(mac.library.project(holder.id)?.sharing)
        }
    }

    /// The other Mac removed its copy from Reqling, so it has the shared project already.
    func testDeletingYourOwnCopyLeavesTheSharedProjectAlone() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        holder.other.lifecycle.removeProject(holder.id)
        await holder.other.restart()
        await sync([holder.other])
        XCTAssertNotNil(holder.other.library.project(holder.id)?.sharing)
        let scope = try setCurrentValue("mine", in: holder.other, holder.id)
        await sync([holder.other, holder.mac])
        XCTAssertEqual(holder.mac.library.currentValues.values(in: scope), [:], "Another project's")

        try holder.mac.lifecycle.deleteProject(holder.id)
        await sync([holder.mac, holder.other])

        XCTAssertNotNil(holder.other.library.project(holder.id)?.sharing)
        XCTAssertEqual(holder.other.storage.trashedNames(), [])
        XCTAssertEqual(holder.mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "mine")))
    }

    /// Sync hears nothing of the deletion.
    func testASharedProjectArrivesAfterYourCopyWentWhileSyncWasOff() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        holder.mac.sync.stop()
        try holder.mac.lifecycle.deleteProject(holder.id)

        await holder.mac.restart()
        await sync([holder.mac])

        XCTAssertNotNil(holder.mac.library.project(holder.id)?.sharing)
    }

    /// iCloud was busy as your copy was to go, and Reqling quit. The shared project's values, kept under the same ID, must
    /// neither keep your copy there nor stay behind here.
    func testDeletingYourOwnCopyFinishesOnceTheSharedProjectIsHere() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        holder.home.zoneDeletionFailure = "Busy"
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac])
        let key = try setSecret("mine", in: holder.mac, id)
        await sync([holder.mac])
        holder.home.zoneDeletionFailure = nil

        await holder.mac.restart()
        XCTAssertTrue(holder.home.zones.contains(.personal(id)), "As soon as the copy went")
        await sync([holder.mac, holder.other])

        XCTAssertFalse(holder.home.zones.contains(.project(id)))
        XCTAssertEqual(holder.other.storage.trashedNames(), ["API.reqling"])
        XCTAssertNotNil(holder.other.library.project(id)?.sharing)
        XCTAssertEqual(try holder.other.storage.secrets.secrets(for: id)[key], "mine")
    }

    /// The other Mac deletes its copy before it hears that it's gone, with its own deletion part way out or not at all, and
    /// hears of it in a fetch of what changed or of everything.
    func testDeletingYourCopyOnBothMacsLeavesTheSharedProjectOnBoth() async throws {
        for (isPartWayOut, fetchesWhole) in [(false, false), (true, false), (false, true), (true, true)] {
            let holder = try await makeCopyHolder()
            defer { holder.cleanUp() }
            let id = holder.id
            let (_, scope) = try await giveTheCopyValues(holder)
            try holder.mac.lifecycle.deleteProject(id)
            await sync([holder.mac])
            _ = try setCurrentValue("my-session", in: holder.mac, id)
            await sync([holder.mac])

            try holder.other.lifecycle.deleteProject(id)
            if isPartWayOut {
                holder.other.transport.sendBatch()
                XCTAssertEqual(holder.other.sync.store?.state.outgoingZoneDeletions, [id])
            }
            if fetchesWhole {
                holder.other.sync.requestRefetch()
            }
            await sync([holder.other])

            XCTAssertEqual(holder.other.sync.store?.state.outgoingTombstones, [])
            XCTAssertEqual(holder.other.sync.store?.state.outgoingZoneDeletions, [])
            for mac in [holder.mac, holder.other] {
                XCTAssertNotNil(mac.library.project(id)?.sharing)
                XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))
            }
            _ = try setCurrentValue("changed", in: holder.other, id)
            await sync([holder.other, holder.mac])
            XCTAssertEqual(holder.mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "changed")))
        }
    }

    /// The copy waits to go with its deletion known, since iCloud was busy, and what comes for it can't land.
    func testEditingACopyDeletedElsewhereDoesntFetchEverythingEachTime() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        let id = holder.id
        _ = try await giveTheCopyValues(holder)
        try holder.mac.library.setSecretValues([:], in: id)
        _ = try setCurrentValue("late", in: holder.mac, id)
        await sync([holder.mac], times: 1)
        holder.home.zoneDeletionFailure = "Busy"
        try holder.mac.lifecycle.deleteProject(id)
        await sync([holder.mac], times: 1)
        await sync([holder.other], times: 1)
        XCTAssertNil(holder.other.library.project(id)?.sharing)
        let resets = holder.other.transport.resets

        for name in ["One", "Two"] {
            try holder.other.library.mutate(id) { $0.name = name }
            await sync([holder.other], times: 1)
        }

        XCTAssertEqual(holder.other.transport.resets, resets)
    }

    /// One that never arrived would otherwise be looked for at every launch.
    func testAShareThatEndedBehindYourOwnCopyIsForgotten() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        cloud.stopSharing(.project(holder.id))
        try holder.mac.lifecycle.deleteProject(holder.id)
        await sync([holder.mac])
        await holder.mac.restart()
        await sync([holder.mac])

        XCTAssertEqual(holder.mac.sync.sharedSync?.store?.state.shares, [:])
        XCTAssertEqual(holder.mac.sharedTransport?.resets, 0, "Nothing left to look for")
    }
}
