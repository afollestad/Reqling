import Foundation
@testable import ReqlingKit
import XCTest

/// Orderings a real transport produces: batches split mid-change, sends before fetches, edits made while sync is
/// paused, and clocks that disagree.
@MainActor
extension LibrarySyncTests {
    /// Its items' IDs run against their order, which an order missing two that arrive together would fall back to.
    func testAProjectThatArrivesInPartsKeepsItsOrder() async throws {
        let id = try macA.lifecycle.createProject(named: "API")
        let nodes = (0..<6).map { _ in RequestNodeID() }.sorted { $0.description > $1.description }
        let environments = (0..<2).map { _ in EnvironmentID() }.sorted { $0.description > $1.description }
        try macA.library.mutate(id) { document in
            document.environments = environments.map { RequestEnvironment(id: $0, name: "Env \($0)") }
            let requests = nodes[1...].map { RequestNode.request(RequestItem(id: $0, name: "Request \($0)", kind: .http(HTTPRequestSpec()))) }
            document.items = [.folder(RequestFolder(id: nodes[0], name: "Folder", children: Array(requests[..<3])))] + requests[3...]
        }

        await macA.transport.fetchChanges()
        while macA.transport.sendBatch(limit: 2) {
            await macB.sync.syncNow(retryingFailures: true)
            macB.tick()
            if macB.library.project(id) != nil {
                try macB.library.mutate(id) { $0.auth = .bearer(token: "\(self.macB.clock)") }
                await macB.sync.syncNow()
            }
        }
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        for mac in [macA!, macB!] {
            let document = try XCTUnwrap(mac.library.document(id))
            XCTAssertEqual(document.items.map(\.id), [nodes[0], nodes[4], nodes[5]])
            XCTAssertEqual(document.folder(nodes[0])?.children.map(\.id), Array(nodes[1...3]))
            XCTAssertEqual(document.environments.map(\.id), environments)
        }
    }

    /// The new order arrives before the moved request's own record, and this Mac edits the folder twice in between.
    func testARequestMovedElsewhereKeepsItsPlaceWhenItsOrderArrivesFirst() async throws {
        let id = try await shareProject()
        let folder = try folderID(in: macA, id)
        let moved = RequestItem(name: "Moved", kind: .http(HTTPRequestSpec()))
        try macA.library.mutate(id) { document in
            document.items.append(.request(moved))
            try document.updateFolder(folder) { $0.children.append(.request(RequestItem(name: "Last", kind: .http(HTTPRequestSpec())))) }
        }
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        try macA.library.mutate(id) { try $0.moveNode(moved.id, to: folder, at: 0) }
        await macA.transport.fetchChanges()
        // Both orders, then the request.
        var limit = 2
        while macA.transport.sendBatch(limit: limit) {
            limit = 1
            await macB.sync.syncNow()
            for _ in 0..<2 {
                macB.tick()
                try macB.library.mutate(id) { try $0.updateFolder(folder) { $0.auth = .bearer(token: "\(self.macB.clock)") } }
                await macB.sync.syncNow()
            }
        }
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        for mac in [macA!, macB!] {
            let children = try XCTUnwrap(mac.library.document(id)?.folder(folder)?.children)
            XCTAssertEqual(children.first?.id, moved.id)
            XCTAssertEqual(children.count, 3)
        }
        try assertListsWhatItHolds(id)
    }

    /// What this Mac itself took out isn't awaited, whether or not its list then conflicts with an edit made elsewhere.
    func testOrdersGoOutWithoutWhatWasMovedOrDeletedHere() async throws {
        for conflicts in [false, true] {
            let id = try await shareProject()
            let folder = try folderID(in: macB, id)
            let inside = try XCTUnwrap(request(in: macB, id)).id
            let requests = (0..<2).map { RequestItem(name: "Request \($0)", kind: .http(HTTPRequestSpec())) }
            let environment = RequestEnvironment(name: "Staging")
            try macB.library.mutate(id) { document in
                document.items += requests.map(RequestNode.request)
                document.environments.append(environment)
            }
            await macB.sync.syncNow()
            await macA.sync.syncNow()
            if conflicts {
                try macA.library.mutate(id) { document in
                    document.auth = .bearer(token: "a")
                    try document.updateFolder(folder) { $0.auth = .bearer(token: "a") }
                }
                await macA.sync.syncNow()
            } else {
                await macB.transport.fetchChanges()
            }

            try macB.library.mutate(id) { document in
                try document.moveNode(inside, to: nil)
                try document.moveNode(requests[0].id, to: folder)
                _ = try document.removeNode(requests[1].id)
                document.environments.removeAll { $0.id == environment.id }
            }
            macB.transport.sendBatch()
            await macB.sync.syncNow()

            try assertListsWhatItHolds(id, conflicts ? "After a conflict" : "Without one")
        }
    }

    /// iCloud refused the request itself, but not the order that lists it.
    func testAnOrderGoesOutWithoutADeletedRequestThatNeverSynced() async throws {
        let id = try await shareProject()
        let folder = try folderID(in: macB, id)
        cloud.payloadLimit = 5_000
        let large = RequestItem(name: "Large", kind: .http(HTTPRequestSpec(url: "https://\(String(repeating: "a", count: 5_000))")))
        try macB.library.mutate(id) { try $0.insert(.request(large), into: folder) }
        await macB.sync.syncNow()
        XCTAssertNil(cloud.record(SyncRecordID(zone: .project(id), name: large.id.description)))

        try macB.library.mutate(id) { _ = try $0.removeNode(large.id) }
        await macB.sync.syncNow()

        try assertListsWhatItHolds(id)
    }

    /// Every list in iCloud names what Mac B holds, no more and no less.
    private func assertListsWhatItHolds(_ id: ProjectID, _ message: String = "") throws {
        for (recordID, record) in try ProjectRecordCoder.records(for: XCTUnwrap(macB.library.document(id))) {
            XCTAssertEqual(cloud.record(recordID).flatMap(ProjectRecordCoder.orders), ProjectRecordCoder.orders(in: record), message)
        }
    }

    /// A folder's deletion split across two batches never leaves its request behind to come back at the top level.
    func testAFolderDeletedAcrossTwoBatchesTakesItsRequestWithIt() async throws {
        let id = try await shareProject()
        let folder = try folderID(in: macA, id)
        let requestID = try XCTUnwrap(request(in: macA, id)).id

        try macA.library.mutate(id) { _ = try $0.removeNode(folder) }
        await macA.transport.fetchChanges()
        // The project's new order, then one deletion at a time, with Mac B fetching after each.
        for _ in 0..<3 {
            macA.transport.sendBatch(limit: 1)
            await macB.sync.syncNow()
        }
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertEqual(macB.library.document(id)?.items, [])
        XCTAssertNil(cloud.record(SyncRecordID(zone: .project(id), name: requestID.description)))
        XCTAssertEqual(macA.library.document(id)?.items, [])
    }

    /// An edit sent before this Mac learns another deleted the project doesn't bring the project back; the next fetch
    /// moves it to the Trash here as usual.
    func testAnEditSentBeforeFetchingADeletionDoesntRecreateTheProject() async throws {
        let id = try await shareProject()

        try macA.lifecycle.deleteProject(id)
        await macA.sync.syncNow()
        try macB.library.mutate(id) { $0.name = "Edited on B" }
        await macB.transport.sendChanges()

        XCTAssertFalse(cloud.zones.contains(.project(id)))

        await macB.sync.syncNow()

        XCTAssertNil(macB.library.project(id))
        XCTAssertEqual(macB.storage.trashedNames(), ["API.reqling"])
        XCTAssertFalse(cloud.zones.contains(.project(id)))
    }

    /// An edit made while deletions wait for a confirmation keeps the time it was made, not the time it goes out.
    func testAnEditMadeWhileDeletionsWaitKeepsItsTime() async throws {
        let first = try await shareProject("One")
        let second = try await shareProject("Two")
        let kept = try await shareProject("Kept")
        try macA.lifecycle.deleteProject(first)
        try macA.lifecycle.deleteProject(second)
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        XCTAssertEqual(Set(caseValues(macB.sync.status)), [first, second])

        macB.tick()
        try macB.library.mutate(kept) { $0.name = "From B, earlier" }
        macA.tick(5)
        try macA.library.mutate(kept) { $0.name = "From A, later" }
        await macA.sync.syncNow()
        macB.tick(10)
        await macB.sync.confirmDeletions(true)
        await macA.sync.syncNow()

        XCTAssertEqual(macB.library.document(kept)?.name, "From A, later")
        XCTAssertEqual(macA.library.document(kept)?.name, "From A, later")
    }

    /// A Mac whose clock runs ahead doesn't win a field it changed earlier than another Mac did.
    func testAClockRunningAheadDoesntWinAnEarlierEdit() async throws {
        macA.clockOffset = 3_600
        let id = try await shareProject()

        macA.tick()
        try macA.library.mutate(id) { $0.name = "From A, earlier" }
        macB.tick(5)
        try macB.library.mutate(id) { $0.name = "From B, later" }
        await macB.sync.syncNow()
        await macA.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertEqual(macA.library.document(id)?.name, "From B, later")
        XCTAssertEqual(macB.library.document(id)?.name, "From B, later")
    }

    /// An edit that lost a merge isn't sent again as a newer one, which would beat a later edit from a third Mac.
    func testAnEditThatLostAMergeIsntResentAsNewer() async throws {
        let macC = try SyncTestMac(cloud: cloud)
        defer { macC.cleanUp() }
        await macC.sync.start()
        let id = try await shareProject()
        await macC.sync.syncNow()

        macB.tick()
        try macB.library.mutate(id) { $0.name = "From B, first" }
        macA.tick()
        try macA.library.mutate(id) { $0.name = "From A, second" }
        await macA.sync.syncNow()
        macC.tick()
        try macC.library.mutate(id) { $0.name = "From C, third" }
        macB.tick()
        await macB.sync.syncNow()
        await macC.sync.syncNow()
        await macB.sync.syncNow()

        XCTAssertEqual(macC.library.document(id)?.name, "From C, third")
        XCTAssertEqual(macB.library.document(id)?.name, "From C, third")
    }

    /// A Mac whose clock runs behind sends its edits on the server's clock, so a later edit of its still wins, and a
    /// relaunch keeps what it measured.
    func testAClockRunningBehindStillWinsALaterEditAfterARelaunch() async throws {
        macA.clockOffset = -3_600
        let id = try await shareProject()
        await macA.restart()

        macB.tick()
        try macB.library.mutate(id) { $0.name = "From B, earlier" }
        macA.tick(5)
        try macA.library.mutate(id) { $0.name = "From A, later" }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        await macA.sync.syncNow()

        XCTAssertEqual(macB.library.document(id)?.name, "From A, later")
        XCTAssertEqual(macA.library.document(id)?.name, "From A, later")
    }

    /// A conflict whose merge can't be written isn't sent again and again: it waits for the next fetch.
    func testAConflictThatCantBeWrittenIsntResentEndlessly() async throws {
        let id = try await shareProject()
        let environment = LibraryRecordCoder.secretsRecordID(id, try XCTUnwrap(macA.library.document(id)).defaultEnvironment.id)
        func setToken(_ value: String, on mac: SyncTestMac) throws {
            try mac.library.mutate(id) { document in
                if let index = document.defaultEnvironment.variables.firstIndex(where: { $0.key == "token" }) {
                    document.defaultEnvironment.variables[index].value = value
                }
            }
        }

        macB.tick()
        try setToken("from B", on: macB)
        macA.tick(5)
        try setToken("from A", on: macA)
        await macA.sync.syncNow()
        let attempts = cloud.saveAttempts[environment] ?? 0
        macB.storage.secrets.isFailingWrites = true
        await macB.transport.sendChanges()

        XCTAssertEqual(cloud.saveAttempts[environment], attempts + 1)
    }

    func testAProjectConflictThatCantBeWrittenIsntResentEndlessly() async throws {
        let id = try await shareProject()
        let shared = try XCTUnwrap(request(in: macA, id))
        let record = SyncRecordID(zone: .project(id), name: shared.id.description)
        macB.tick()
        try macB.library.mutate(id) { try $0.updateRequest(shared.id) { $0.name = "From B" } }
        macA.tick(5)
        try macA.library.mutate(id) { try $0.updateRequest(shared.id) { $0.kind = .http(HTTPRequestSpec(url: "https://a")) } }
        await macA.sync.syncNow()
        let attempts = cloud.saveAttempts[record] ?? 0
        let folder = try XCTUnwrap(macB.library.project(id)).url.appendingPathComponent("requests/users").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder) }

        await macB.transport.sendChanges()

        XCTAssertEqual(cloud.saveAttempts[record], attempts + 1)
    }
}
