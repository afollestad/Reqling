import CryptoKit
import Foundation
@testable import ReqlingKit
import XCTest

@MainActor
final class SyncBaseStoreTests: XCTestCase {
    /// Damage to one part of the state, such as the bases, loses only that part, never which projects are held back.
    func testADamagedFieldLosesOnlyItself() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let key = SymmetricKey(size: .bits256)
        let excluded = ProjectID()
        let store = SyncBaseStore(directory: directory.url, account: "account", key: key)
        store.update { state in
            state.excluded = [excluded]
            state.bases["project-x/record"] = SyncBaseStore.Base(fingerprint: "f", tree: OrderedJSONCodable(.null), secrets: [:])
        }
        store.save()

        let url = store.directory.appendingPathComponent("state.json")
        var state = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(contentsOf: url)) as? [String: Any])
        state["bases"] = "damaged"
        try JSONSerialization.data(withJSONObject: state).write(to: url)
        let reopened = SyncBaseStore(directory: directory.url, account: "account", key: key)

        XCTAssertEqual(reopened.state.excluded, [excluded])
        XCTAssertTrue(reopened.state.bases.isEmpty)
    }

    func testAFileThatCannotBeReadIsSetAsideAndTheOtherKeepsTheChoices() throws {
        for unread in ["state", "choices"] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let key = SymmetricKey(size: .bits256)
            let excluded = ProjectID()
            let store = SyncBaseStore(directory: directory.url, account: "account", key: key)
            store.update { $0.excluded = [excluded] }
            store.save()
            let file = store.directory.appendingPathComponent("\(unread).json")
            try FileManager.default.setAttributes([.posixPermissions: 0], ofItemAtPath: file.path)

            let reopened = SyncBaseStore(directory: directory.url, account: "account", key: key)
            reopened.save()

            XCTAssertEqual(reopened.state.excluded, [excluded])
            let names = try FileManager.default.contentsOfDirectory(atPath: store.directory.path)
            XCTAssertEqual(names.filter { $0.hasPrefix("\(unread).corrupt-") }.count, 1)
            XCTAssertNoThrow(try Data(contentsOf: file), "Written again, so the next launch has both")
        }
    }

    /// Records arrive in any order, and only what's listed ahead of them is waited for.
    func testAListAwaitsOnlyWhatHasntArrived() throws {
        let request = RequestItem(name: "Request", kind: .http(HTTPRequestSpec()))
        let folder = RequestFolder(name: "Folder", children: [.request(request)])
        let environment = RequestEnvironment(name: "Staging")
        var document = ProjectDocument(name: "API")
        document.items = [.folder(folder)]
        document.environments = [environment]
        let zone = SyncZone.project(document.id)
        let records = try ProjectRecordCoder.records(for: document)
        let header = SyncRecordID(zone: zone, name: SyncRecordID.projectName)
        let ids = [folder.id.description, request.id.description, environment.id.description].map { SyncRecordID(zone: zone, name: $0) }

        for order in [[header] + ids, ids.reversed() + [header]] {
            let directory = try TemporaryDirectory()
            defer { directory.remove() }
            let store = SyncBaseStore(directory: directory.url, account: "account", key: SymmetricKey(size: .bits256))
            for id in order {
                store.setBase(from: try XCTUnwrap(records[id]))
                if id == header, order.first == header {
                    XCTAssertEqual(store.base(header)?.awaited, [ids[0].name, ids[2].name])
                }
            }
            XCTAssertNil(store.base(header)?.awaited?.first)
            XCTAssertNil(store.base(ids[0])?.awaited?.first)
        }
    }

    /// Someone who shares the project can list anything.
    func testAListAwaitsNoMoreThanItsLimitAndOnlyIDsAsReqlingWritesThem() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let store = SyncBaseStore(directory: directory.url, account: "account", key: SymmetricKey(size: .bits256))
        let document = ProjectDocument(name: "API")
        let header = SyncRecordID(zone: .project(document.id), name: SyncRecordID.projectName)
        var record = try XCTUnwrap(try ProjectRecordCoder.records(for: document)[header])
        let ids = (0...SyncBaseStore.awaitedLimit).map { _ in RequestNodeID().description }

        ProjectRecordCoder.setOrder(["made up", ids[0].uppercased()] + ids.dropLast(), forKey: "itemOrder", in: &record)
        store.setBase(from: record)
        let within = store.base(header)?.awaited
        ProjectRecordCoder.setOrder(ids, forKey: "itemOrder", in: &record)
        store.setBase(from: record)

        XCTAssertEqual(within?.subtracting(ids), [])
        XCTAssertEqual(within?.count, SyncBaseStore.awaitedLimit)
        XCTAssertNil(store.base(header)?.awaited)
    }

    /// A deletion kept past what it was made for would go out against what came after it.
    func testForgettingAZoneKeepsOnlyItsEditsWhenAsked() throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let store = SyncBaseStore(directory: directory.url, account: "account", key: SymmetricKey(size: .bits256))
        let zone = SyncZone.personal(ProjectID())
        let edit = SyncRecordID(zone: zone, name: "secrets")
        let deletion = SyncRecordID(zone: zone, name: "values")
        store.notePending(edit, fingerprint: "f", at: Date(timeIntervalSince1970: 1))
        store.notePending(deletion, fingerprint: nil, at: Date(timeIntervalSince1970: 1))

        store.forget(zone, keepingEdits: true)
        XCTAssertEqual(Array(store.state.pending.keys), [edit.description])

        store.forget(zone)
        XCTAssertTrue(store.state.pending.isEmpty)
    }
}
