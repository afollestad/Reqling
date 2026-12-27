import Foundation
@testable import ReqlingKit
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
}
