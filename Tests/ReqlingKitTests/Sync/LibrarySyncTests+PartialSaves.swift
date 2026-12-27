import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// Another Mac's changes that were only partly saved here, since a folder refused the rest.
@MainActor
extension LibrarySyncTests {
    /// The refused folder holds the other request, then the deleted one, whose edit then arrives only later.
    func testAnEditThatBeatsADeletionHereDoesSoThoughItsSaveFailedPartWay() async throws {
        for isOutside in [false, true] {
            for (deleted, file) in ["first/first.json", "second/second.json"].enumerated() {
                let (id, requests) = try await shareTwoRequests()
                if isOutside {
                    try FileManager.default.removeItem(at: macB.storage.projectURL(id).appendingPathComponent("requests/" + file))
                } else {
                    try macB.library.mutate(id) { _ = try $0.removeNode(requests[deleted]) }
                }
                macA.tick(5)
                try setURL("https://edited", of: requests, in: id)
                await macA.sync.syncNow()

                try await withSecondLocked(in: id) { await macB.sync.syncNow() }
                await macB.sync.syncNow(retryingFailures: true)
                await macA.sync.syncNow()

                for mac in [macA!, macB!] {
                    XCTAssertEqual(try urls(in: mac, id), ["https://edited", "https://edited"], "Outside: \(isOutside), \(file)")
                }
            }
        }
    }

    func testADeletionThatCouldntLandIsntUndone() async throws {
        let (id, requests) = try await shareTwoRequests()
        try macA.library.mutate(id) { _ = try $0.removeNode(requests[1]) }
        await macA.sync.syncNow()

        try await withSecondLocked(in: id) { await macB.sync.syncNow() }
        XCTAssertEqual(try urls(in: macB, id).count, 2)
        await macB.sync.syncNow(retryingFailures: true)
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(try urls(in: mac, id), ["https://api"])
        }
    }

    /// The other Mac has meanwhile deleted the request, taken its own change back, or made a newer edit than this Mac's.
    func testAnUnsentEditMergedBeforeASaveFailedPartWayStaysThisMacs() async throws {
        for next in ["deleted", "taken back", "renamed"] {
            let (id, requests) = try await shareTwoRequests()
            try macB.library.mutate(id) { try $0.updateRequest(requests[0]) { $0.name = "From B" } }
            try setURL("https://edited", of: requests, in: id)
            await macA.sync.syncNow()
            macA.tick(3)
            switch next {
            case "deleted": try macA.library.mutate(id) { _ = try $0.removeNode(requests[0]) }
            case "taken back": try setURL("https://api", of: [requests[0]], in: id)
            default: try macA.library.mutate(id) { try $0.updateRequest(requests[0]) { $0.name = "From A" } }
            }
            macB.tick(3)
            try await withSecondLocked(in: id) { await macB.transport.fetchChanges() }
            XCTAssertEqual(try urls(in: macB, id), ["https://edited", "https://api"], next)

            await macA.sync.syncNow()
            await macB.sync.syncNow(retryingFailures: true)
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                XCTAssertEqual(mac.library.document(id)?.request(requests[0])?.name, next == "renamed" ? "From A" : "From B", next)
                XCTAssertEqual(try urls(in: mac, id), [next == "taken back" ? "https://api" : "https://edited", "https://edited"], next)
            }
        }
    }

    func testAnUnsentEditOfAProjectWhoseItemsPartlyLandedStaysThisMacs() async throws {
        let (id, requests) = try await shareTwoRequests()
        let auth = HTTPAuth.basic(username: "from-b", password: "")
        try macB.library.mutate(id) { $0.auth = auth }
        try macA.library.mutate(id) { document in
            document.name = "Other"
            document.items.append(.request(RequestItem(name: "Third", kind: .http(HTTPRequestSpec()))))
            try document.updateRequest(requests[1]) { $0.kind = .http(HTTPRequestSpec(url: "https://edited")) }
        }
        await macA.sync.syncNow()
        try await withSecondLocked(in: id) { await macB.transport.fetchChanges() }
        XCTAssertEqual(macB.library.document(id)?.name, "Other")

        try macA.library.mutate(id) { $0.name = "Another" }
        await macA.sync.syncNow()
        await macB.sync.syncNow(retryingFailures: true)
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.name, "Another")
            XCTAssertEqual(mac.library.document(id)?.auth, auth)
            XCTAssertEqual(mac.library.document(id)?.items.count, 3)
        }
    }

    /// The owner's older Mac saved the value, with its secrets beside it.
    func testAnOwnersValueTakenBackAfterAParticipantsSaveFailedPartWayStaysTakenBack() async throws {
        let (participant, _) = try await makeParticipant()
        defer { participant.cleanUp() }
        let (id, requests) = try await shareTwoRequests()
        cloud.share(.project(id), with: Self.participantAccount)
        await participant.sync.syncNow()
        var changed = try XCTUnwrap(macA.library.document(id))
        changed.defaultEnvironment.variables.append(Variable(key: "region", value: "eu"))
        try setURL("https://edited", of: [requests[1]], in: id)
        await macA.sync.syncNow()
        let recordID = SyncRecordID(zone: .project(id), name: changed.defaultEnvironment.id.description)
        let original = try XCTUnwrap(cloud.record(recordID))
        var older = original
        older.payload = try XCTUnwrap(ProjectRecordCoder.records(for: changed)[recordID]).payload
        older.secrets = ["token": "owner-s3cret"]
        _ = cloud.save(older)

        try await withSecondLocked(in: id, on: participant) { await participant.sync.syncNow() }
        XCTAssertEqual(participant.library.document(id)?.defaultEnvironment.variables.last?.value, "eu")
        var takenBack = try XCTUnwrap(cloud.record(recordID))
        takenBack.payload = original.payload
        _ = cloud.save(takenBack)
        await participant.sync.syncNow(retryingFailures: true)

        XCTAssertEqual(cloud.record(recordID)?.payload, original.payload)
        XCTAssertEqual(participant.library.document(id)?.defaultEnvironment.variables.contains { $0.key == "region" }, false)
    }

    func testAFolderThatCameAsASaveFailedPartWayComesOnce() async throws {
        for isNested in [false, true] {
            let (id, requests) = try await shareTwoRequests()
            let ping = RequestItem(name: "Ping", kind: .http(HTTPRequestSpec(url: "https://ping")))
            let third = RequestFolder(name: "Third", children: [.request(ping)])
            try macA.library.mutate(id) { document in
                let parent = isNested ? document.items.last?.id : nil
                try document.insert(.folder(third), into: parent, at: nil)
                try document.updateRequest(requests[1]) { $0.kind = .http(HTTPRequestSpec(url: "https://edited")) }
            }
            let items = try XCTUnwrap(macA.library.document(id)).items
            await macA.sync.syncNow()

            for _ in 0..<2 {
                try await withSecondLocked(in: id) { await macB.sync.syncNow(retryingFailures: true) }
            }
            await macB.sync.syncNow(retryingFailures: true)
            try macB.library.mutate(id) { $0.name = "Renamed" }
            await macB.sync.syncNow()
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                XCTAssertEqual(mac.library.document(id)?.items, items, "Nested: \(isNested)")
            }
        }
    }

    /// As on a disk that fills up between the two.
    func testAFolderMadeWithoutItsFileIsntKept() async throws {
        let (id, _) = try await shareTwoRequests()
        try macA.library.mutate(id) { $0.items.append(.folder(RequestFolder(name: "Third", children: []))) }
        await macA.sync.syncNow()
        let requests = macB.storage.projectURL(id).appendingPathComponent("requests").path

        try changeAccess("+a", "everyone deny add_file,directory_inherit,only_inherit", to: requests)
        await macB.sync.syncNow()
        XCTAssertEqual(macB.library.document(id)?.items.map(\.name), ["First", "Second"])
        try changeAccess("-N", to: requests)
        await macB.sync.syncNow(retryingFailures: true)

        XCTAssertEqual(macB.library.document(id), macA.library.document(id))
    }

    func testARequestRenamedAsASaveFailedPartWayKeepsItsPlace() async throws {
        let (id, requests) = try await shareTwoRequests()
        let names = ["Ping", "Pong"].map { RequestItem(name: $0, kind: .http(HTTPRequestSpec())) }
        try macA.library.mutate(id) { $0.items.append(.folder(RequestFolder(name: "Zed", children: names.map { .request($0) }))) }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        try macA.library.mutate(id) { try $0.updateRequest(names[0].id) { $0.name = "Status" } }
        try setURL("https://edited", of: [requests[1]], in: id)
        let items = try XCTUnwrap(macA.library.document(id)).items
        await macA.sync.syncNow()

        try await withSecondLocked(in: id) { await macB.sync.syncNow() }
        await macB.sync.syncNow(retryingFailures: true)
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.items, items)
        }
    }

    /// The project's own file lists what else arrived with its new name, and is written before it.
    func testAProjectsNameTakenBackAfterASaveFailedPartWayStaysTakenBack() async throws {
        for addition in ["request", "environment"] {
            let (id, requests) = try await shareTwoRequests()
            try macA.library.mutate(id) { document in
                document.name = "Other"
                if addition == "request" {
                    document.items.append(.request(RequestItem(name: "Third", kind: .http(HTTPRequestSpec()))))
                } else {
                    document.environments.insert(RequestEnvironment(name: "Staging", variables: []), at: 0)
                }
                try document.updateRequest(requests[1]) { $0.kind = .http(HTTPRequestSpec(url: "https://edited")) }
            }
            await macA.sync.syncNow()
            let environments = macB.storage.projectURL(id).appendingPathComponent("environments").path
            if addition == "environment" {
                try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: environments)
            }
            try await withSecondLocked(in: id) { await macB.sync.syncNow() }
            XCTAssertEqual(macB.library.document(id)?.name, "Other", addition)
            macA.tick()
            try macA.library.mutate(id) { $0.name = "API" }
            await macA.sync.syncNow()

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: environments)
            await macB.sync.syncNow(retryingFailures: true)
            await macA.sync.syncNow()

            let expected = try XCTUnwrap(macA.library.document(id))
            XCTAssertEqual(expected.name, "API", addition)
            XCTAssertEqual(expected.items.count + expected.environments.count, 3, addition)
            XCTAssertEqual(macB.library.document(id), expected, addition)
        }
    }

    func testARequestThatDidntLandKeepsItsPlaceThoughTheProjectIsEditedMeanwhile() async throws {
        let (id, requests) = try await shareTwoRequests()
        try macA.library.mutate(id) { $0.items.append(.request(RequestItem(name: "Last", kind: .http(HTTPRequestSpec())))) }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        try macA.library.mutate(id) { document in
            document.items.insert(.request(RequestItem(name: "Third", kind: .http(HTTPRequestSpec()))), at: 2)
            try document.updateRequest(requests[1]) { $0.kind = .http(HTTPRequestSpec(url: "https://edited")) }
        }
        let items = try XCTUnwrap(macA.library.document(id)).items
        await macA.sync.syncNow()

        try await withSecondLocked(in: id) {
            await macB.sync.syncNow()
            try? macB.library.mutate(id) { $0.name = "Renamed" }
            await macB.sync.syncNow()
        }
        XCTAssertEqual(macB.library.document(id)?.items.map(\.name), ["First", "Second", "Last"])
        await macA.sync.syncNow()
        await macB.sync.syncNow(retryingFailures: true)
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.name, "Renamed")
            XCTAssertEqual(mac.library.document(id)?.items, items)
        }
    }

    /// Mac B's save writes Mac A's change to one request, then is refused the folder of the other.
    func testAChangeTakenBackAfterASaveFailedPartWayStaysTakenBack() async throws {
        let id = try await shareProject()
        let shared = try XCTUnwrap(request(in: macA, id))
        let ping = RequestItem(name: "Ping", kind: .http(HTTPRequestSpec(url: "https://ping")))
        try macA.library.mutate(id) { $0.items.insert(.request(ping), at: 0) }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        let users = try XCTUnwrap(macB.library.project(id)).url.appendingPathComponent("requests/users").path
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: users) }
        let changes: [(String, (inout ProjectDocument) throws -> Void)] = [
            ("edited", { try $0.updateRequest(ping.id) { $0.kind = .http(HTTPRequestSpec(url: "https://changed")) } }),
            ("deleted", { $0.items.removeAll { $0.id == ping.id } })
        ]
        for (name, change) in changes {
            let before = try XCTUnwrap(macA.library.document(id))
            macA.tick()
            try macA.library.mutate(id) {
                try change(&$0)
                try $0.updateRequest(shared.id) { $0.kind = .http(HTTPRequestSpec(url: "https://\(name)")) }
            }
            await macA.sync.syncNow()
            try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: users)
            await macB.sync.syncNow()
            let held = try XCTUnwrap(macB.library.document(id)).allRequests.map(\.0).first { $0.id == ping.id }
            XCTAssertNotEqual(held?.kind.httpSpec?.url, "https://ping", "The first part of the save landed")
            macA.tick()
            try macA.library.mutate(id) { $0.items = before.items }
            await macA.sync.syncNow()

            try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: users)
            await macB.sync.syncNow(retryingFailures: true)
            try macB.library.mutate(id) { $0.name = "\(name) here" }
            await macB.sync.syncNow()
            await macA.sync.syncNow()

            for mac in [macA!, macB!] {
                let request = try XCTUnwrap(mac.library.document(id)).allRequests.map(\.0).first { $0.id == ping.id }
                XCTAssertEqual(request?.kind.httpSpec?.url, "https://ping", name)
            }
        }
    }

    func testARequestAddedAfterASaveFailedPartWayKeepsItsPlace() async throws {
        let (id, requests) = try await shareTwoRequests()
        try macA.library.mutate(id) { $0.items.append(.request(RequestItem(name: "Last", kind: .http(HTTPRequestSpec())))) }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        try setURL("https://1", of: [requests[1]], in: id)
        await macA.sync.syncNow()
        try await withSecondLocked(in: id) { await macB.sync.syncNow() }

        try macA.library.mutate(id) { $0.items.insert(.request(RequestItem(name: "Third", kind: .http(HTTPRequestSpec()))), at: 2) }
        await macA.sync.syncNow()
        try await withSecondLocked(in: id) { await macB.sync.syncNow(retryingFailures: true) }
        await macB.sync.syncNow(retryingFailures: true)

        XCTAssertEqual(macB.library.document(id)?.items.map(\.name), ["First", "Second", "Third", "Last"])
    }

    func testAnUnsentEditKeepsItsTimeWhenASaveFailedPartWay() async throws {
        let (id, requests) = try await shareTwoRequests()
        cloud.saveFailure = "Offline"
        macB.tick()
        try macB.library.mutate(id) { $0.auth = .basic(username: "b", password: "") }
        await macB.sync.syncNow()
        let record = SyncRecordID(zone: .project(id), name: SyncRecordID.projectName)
        let edited = try XCTUnwrap(macB.sync.store?.pendingEdit(record))

        cloud.saveFailure = nil
        try macA.library.mutate(id) { $0.items.append(.request(RequestItem(name: "Third", kind: .http(HTTPRequestSpec())))) }
        try setURL("https://1", of: [requests[1]], in: id)
        await macA.sync.syncNow()
        cloud.saveFailure = "Offline"
        macB.tick()
        try await withSecondLocked(in: id) { await macB.sync.syncNow() }
        try macB.library.mutate(id) { document in try document.updateRequest(requests[0]) { $0.name = "Renamed" } }

        XCTAssertEqual(macB.sync.store?.pendingEdit(record), edited)
    }

    func testANameTakenBackAfterSavesThatFailedPartWayDoesntComeBack() async throws {
        let (id, requests) = try await shareTwoRequests()
        let third = RequestItem(name: "Third", kind: .http(HTTPRequestSpec()))
        try macA.library.mutate(id) { $0.items.append(.request(third)) }
        try setURL("https://1", of: [requests[1]], in: id)
        await macA.sync.syncNow()
        try await withSecondLocked(in: id) { await macB.sync.syncNow() }
        try macA.library.mutate(id) {
            $0.name = "Two"
            $0.items.append(.request(RequestItem(name: "Fourth", kind: .http(HTTPRequestSpec()))))
        }
        await macA.sync.syncNow()
        try await withSecondLocked(in: id) { await macB.sync.syncNow(retryingFailures: true) }
        try macA.library.mutate(id) { $0.name = "API" }
        await macA.sync.syncNow()
        await macB.sync.syncNow(retryingFailures: true)
        await macA.sync.syncNow()

        for mac in [macA!, macB!] {
            XCTAssertEqual(mac.library.document(id)?.name, "API")
        }
    }

    /// A project on both Macs with a request in each of two folders, saved in that order.
    private func shareTwoRequests() async throws -> (project: ProjectID, requests: [RequestNodeID]) {
        let id = try macA.lifecycle.createProject(named: "API")
        let requests = ["First", "Second"].map { RequestItem(name: $0, kind: .http(HTTPRequestSpec(url: "https://api"))) }
        try macA.library.mutate(id) { $0.items = requests.map { .folder(RequestFolder(name: $0.name, children: [.request($0)])) } }
        await macA.sync.syncNow()
        await macB.sync.syncNow()
        return (id, requests.map(\.id))
    }

    private func setURL(_ url: String, of requests: [RequestNodeID], in id: ProjectID) throws {
        try macA.library.mutate(id) { document in
            for request in requests {
                try document.updateRequest(request) { $0.kind = .http(HTTPRequestSpec(url: url)) }
            }
        }
    }

    private func urls(in mac: SyncTestMac, _ id: ProjectID) throws -> [String?] {
        try XCTUnwrap(mac.library.document(id)).allRequests.map(\.0.kind.httpSpec?.url)
    }

    private func changeAccess(_ arguments: String..., to path: String) throws {
        let process = try Process.run(URL(fileURLWithPath: "/bin/chmod"), arguments: arguments + [path])
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
    }

    /// Runs `body` while nothing in `mac`'s second folder, `macB`'s unless given, can be saved.
    private func withSecondLocked(in id: ProjectID, on mac: SyncTestMac? = nil, _ body: () async -> Void) async throws {
        let folder = try XCTUnwrap((mac ?? macB).library.project(id)).url.appendingPathComponent("requests/second").path
        try FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder)
        await body()
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: folder)
    }
}
