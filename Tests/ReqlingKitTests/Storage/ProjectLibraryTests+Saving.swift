import Foundation
import ReqlingKit
import XCTest

/// Saves that must refuse, roll back, or leave files alone rather than lose data.
@MainActor
extension ProjectLibraryTests {
    func testAnUnreadableDefaultEnvironmentBlocksSavesInsteadOfBeingReplaced() throws {
        let id = try fixture.library.createProject(named: "Conflicted")
        try fixture.library.mutate(id) { $0.defaultEnvironment.variables.append(Variable(key: "base", value: "https://api")) }
        let conflicted = "<<<<<<< HEAD\n{}\n=======\n{}\n>>>>>>> theirs\n"
        try fixture.write(conflicted, to: "environments/default.json", in: id)
        fixture.library.reload(id)

        XCTAssertThrowsError(try fixture.library.mutate(id) { $0.name = "Renamed" }) { error in
            XCTAssertEqual(error as? ProjectStorageError, .unreadableFileInTheWay("environments/default.json"))
        }
        XCTAssertEqual(try fixture.contents("environments/default.json", in: id), conflicted)
    }

    func testSecretsOfADeletedEnvironmentSurviveASaveThatFails() throws {
        let id = try fixture.library.createProject(named: "Vault")
        let staging = RequestEnvironment(name: "Staging", variables: [Variable(key: "token", value: "s3cr3t", isSecret: true)])
        try fixture.library.mutate(id) { $0.environments.append(staging) }
        fixture.trash.isFailing = true

        XCTAssertThrowsError(try fixture.library.mutate(id) { $0.environments.removeAll() })
        XCTAssertEqual(try fixture.secrets.secrets(for: id).values.sorted(), ["s3cr3t"])
        XCTAssertEqual(fixture.library.document(id)?.environments.first?.variables.first?.value, "s3cr3t")

        fixture.trash.isFailing = false
        try fixture.library.mutate(id) { $0.environments.removeAll() }
        XCTAssertTrue(try fixture.secrets.secrets(for: id).isEmpty)
    }

    func testAFailedSaveMovesLiftedItemsBackWhereTheyCameFrom() throws {
        let id = try fixture.library.createProject(named: "Rollback")
        let folder = RequestFolder(name: "Accounts")
        let child = RequestItem.http("List")
        let doomed = RequestItem.http("Doomed")
        let staging = RequestEnvironment(name: "Staging")
        try fixture.library.mutate(id) { document in
            try document.insert(.folder(folder), into: nil)
            try document.insert(.request(child), into: folder.id)
            try document.insert(.request(doomed), into: nil)
            document.environments = [staging]
        }
        fixture.trash.isFailing = true

        XCTAssertThrowsError(try fixture.library.mutate(id) { document in
            try document.updateFolder(folder.id) { $0.name = "Billing" }
            try document.updateRequest(child.id) { $0.name = "Listing" }
            try document.removeNode(doomed.id)
            document.environments[0].name = "Live"
        })

        XCTAssertTrue(fixture.exists("requests/accounts/list.json", in: id))
        XCTAssertTrue(fixture.exists("requests/doomed.json", in: id))
        XCTAssertTrue(fixture.exists("environments/staging.json", in: id))
        XCTAssertFalse(fixture.exists(".reqling-sync", in: id))
        XCTAssertEqual(fixture.library.document(id)?.folder(folder.id)?.children.map(\.name), ["List"])
    }

    func testOneSaveMovesRenamesAndRemovesNestedItemsAsTheDocumentSays() throws {
        let id = try fixture.library.createProject(named: "Reshaped")
        let (outer, inner, doomed) = (RequestFolder(name: "Outer"), RequestFolder(name: "Inner"), RequestFolder(name: "Doomed"))
        let (deep, saved, old) = (RequestItem.http("Deep"), RequestItem.http("Saved"), RequestItem.http("Old"))
        // Named for the directory they're all in, so a path that lost its folder would name that.
        let within = RequestFolder(name: "Requests")
        try fixture.library.mutate(id) { document in
            try document.insert(.folder(outer), into: nil)
            try document.insert(.folder(inner), into: outer.id)
            try document.insert(.request(deep), into: inner.id)
            try document.insert(.request(.http("Stays")), into: inner.id)
            try document.insert(.request(old), into: inner.id)
            try document.insert(.folder(doomed), into: nil)
            try document.insert(.folder(within), into: doomed.id)
            try document.insert(.request(saved), into: doomed.id)
        }

        try fixture.library.mutate(id) { document in
            try document.updateFolder(outer.id) { $0.name = "Renamed" }
            try document.moveNode(inner.id, to: nil)
            try document.moveNode(deep.id, to: outer.id)
            try document.moveNode(saved.id, to: inner.id)
            try document.removeNode(old.id)
            try document.removeNode(doomed.id)
        }

        XCTAssertEqual(try fixture.requestFiles(in: id), [
            "inner/_folder.json", "inner/saved.json", "inner/stays.json", "renamed/_folder.json", "renamed/deep.json"
        ])
        XCTAssertEqual(fixture.trashedNames(), ["doomed", "old.json"])
        XCTAssertEqual(fixture.relaunched().document(id), fixture.library.document(id))
    }

    func testARepeatedNameTakesTheFirstFreeNumber() throws {
        let id = try fixture.library.createProject(named: "Numbers")
        let pings = (0..<4).map { _ in RequestItem.http("Ping") }
        try fixture.library.mutate(id) { document in
            try pings.forEach { try document.insert(.request($0), into: nil) }
        }

        try fixture.library.mutate(id) { document in
            try document.removeNode(pings[1].id)
            for name in ["Ping", "Ping", "Ping-6", "Ping"] {
                try document.insert(.request(.http(name)), into: nil)
            }
        }

        XCTAssertEqual(try fixture.requestFiles(in: id), [
            "ping-2.json", "ping-3.json", "ping-4.json", "ping-5.json", "ping-6.json", "ping-7.json", "ping.json"
        ])
    }

    func testWhatASaveTakesAwayLeavesRoomForItsReplacement() throws {
        let id = try fixture.library.createProject(named: "Replaced")
        let group = RequestFolder(name: "Group")
        var health = RequestItem.http("Health")
        health.scripts.preRequest = "// first"
        try fixture.library.mutate(id) { document in
            try document.insert(.folder(group), into: nil)
            try document.insert(.request(health), into: nil)
            document.environments = [RequestEnvironment(name: "Staging")]
        }
        // Another tool's file, which the change monitor hasn't reported yet, goes with its folder.
        try fixture.write("{}", to: "requests/group/new.json", in: id)
        let newGroup = RequestFolder(name: "Group")
        var newHealth = RequestItem.http("Health")
        newHealth.scripts.preRequest = "// second"

        try fixture.library.mutate(id) { document in
            try document.removeNode(group.id)
            try document.removeNode(health.id)
            try document.insert(.folder(newGroup), into: nil)
            try document.insert(.request(.http("New")), into: newGroup.id)
            try document.insert(.request(newHealth), into: nil)
            document.environments = [RequestEnvironment(name: "Staging")]
        }

        XCTAssertEqual(fixture.trashedNames(), ["group", "health.json", "health.pre.js", "staging.json"])
        XCTAssertEqual(fixture.relaunched().document(id), fixture.library.document(id))
    }

    func testUnreadableEntriesMoveWithTheirFolderAndKeepTheirNames() throws {
        let id = try fixture.library.createProject(named: "Travel")
        let accounts = RequestFolder(name: "Accounts")
        let users = RequestFolder(name: "Users")
        try fixture.library.mutate(id) { document in
            try document.insert(.folder(accounts), into: nil)
            try document.insert(.folder(users), into: nil)
        }
        try fixture.write("{ broken", to: "requests/accounts/health.json", in: id)
        try fixture.write("{ broken", to: "requests/users/ping.json", in: id)
        fixture.library.reload(id)

        // Across two saves with no reload between them, as when the change monitor has not caught up yet.
        try fixture.library.mutate(id) { try $0.updateFolder(accounts.id) { $0.name = "Billing" } }
        try fixture.library.mutate(id) { try $0.insert(.request(.http("Health")), into: accounts.id) }
        // Within one save.
        try fixture.library.mutate(id) { document in
            try document.updateFolder(users.id) { $0.name = "People" }
            try document.insert(.request(.http("Ping")), into: users.id)
        }

        XCTAssertEqual(try fixture.contents("requests/billing/health.json", in: id), "{ broken")
        XCTAssertTrue(fixture.exists("requests/billing/health-2.json", in: id))
        XCTAssertEqual(try fixture.contents("requests/people/ping.json", in: id), "{ broken")
        XCTAssertTrue(fixture.exists("requests/people/ping-2.json", in: id))
    }

    func testUnreadableItemsKeepTheirPlaceSoTheParentFileIsNotRewritten() throws {
        let id = try fixture.library.createProject(named: "Places")
        let first = RequestItem.http("Alpha")
        try fixture.library.mutate(id) { document in
            for request in [first, .http("Health"), .http("Omega")] {
                try document.insert(.request(request), into: nil)
            }
        }
        try fixture.write("{ broken", to: "requests/health.json", in: id)
        fixture.library.reload(id)
        let projectFile = try fixture.contents("project.json", in: id)

        try fixture.library.mutate(id) { try $0.updateRequest(first.id) { $0.kind = .http(HTTPRequestSpec(url: "https://changed")) } }

        XCTAssertEqual(try fixture.contents("project.json", in: id), projectFile)
    }

    func testANewFilesTakenPathRefusesTheSaveBeforeAnythingMoves() throws {
        let id = try fixture.library.createProject(named: "Taken")
        let old = RequestItem.http("Old")
        let health = RequestItem.http("Health")
        try fixture.library.mutate(id) { document in
            try document.insert(.request(old), into: nil)
            try document.insert(.request(health), into: nil)
        }
        // Another tool adds a file the change monitor has not reported yet.
        try fixture.write("{}", to: "requests/new.json", in: id)

        XCTAssertThrowsError(try fixture.library.mutate(id) { document in
            try document.updateRequest(old.id) { $0.name = "Older" }
            try document.insert(.request(.http("New")), into: nil)
        }) { error in
            XCTAssertEqual(error as? ProjectStorageError, .changedOnDisk("requests/new.json"))
        }
        XCTAssertTrue(fixture.exists("requests/old.json", in: id))
        XCTAssertEqual(try fixture.contents("requests/new.json", in: id), "{}")

        // A path this save vacates is free for a new file.
        try fixture.library.mutate(id) { document in
            try document.removeNode(health.id)
            try document.insert(.request(.http("Health")), into: nil)
        }
        XCTAssertTrue(fixture.exists("requests/health.json", in: id))
    }

    func testANameFreedByARenameCanBeTakenInTheSameSave() throws {
        let id = try fixture.library.createProject(named: "Freed")
        let health = RequestItem.http("Health")
        try fixture.library.mutate(id) { document in
            try document.insert(.request(health), into: nil)
            document.environments = [RequestEnvironment(name: "Staging")]
        }

        try fixture.library.mutate(id) { document in
            try document.updateRequest(health.id) { $0.name = "Status" }
            try document.insert(.request(.http("Health")), into: nil)
            document.environments[0].name = "Live"
            document.environments.append(RequestEnvironment(name: "Staging"))
        }

        let loaded = try XCTUnwrap(fixture.relaunched().document(id))
        XCTAssertEqual(loaded.items.map(\.name), ["Status", "Health"])
        XCTAssertEqual(loaded.items.first?.id, health.id)
        XCTAssertEqual(loaded.environments.map(\.name), ["Live", "Staging"])
    }

    func testAScriptEmptiedAsItsRequestMovesIntoANewFolderIsTrashed() throws {
        let id = try fixture.library.createProject(named: "Emptied")
        var ping = RequestItem.http("Ping")
        ping.scripts.preRequest = "a"
        try fixture.library.mutate(id) { try $0.insert(.request(ping), into: nil) }
        let folder = RequestFolder(name: "New")

        try fixture.library.mutate(id) { document in
            try document.insert(.folder(folder), into: nil)
            try document.moveNode(ping.id, to: folder.id)
            try document.updateRequest(ping.id) { $0.scripts.preRequest = "" }
        }

        XCTAssertEqual(fixture.trashedNames(), ["ping.pre.js"])
        XCTAssertEqual(fixture.relaunched().document(id)?.request(ping.id)?.scripts.preRequest, "")
    }

    func testASaveMovesNothingThatStaysWhereItIs() throws {
        let id = try fixture.library.createProject(named: "Still")
        let folder = RequestFolder(name: "Folder", children: [.request(.http("Ping"))])
        try fixture.library.mutate(id) { try $0.insert(.folder(folder), into: nil) }
        let directory = try XCTUnwrap(fixture.library.project(id)).url.appendingPathComponent("requests/folder")
        let earlier = Date(timeIntervalSince1970: 1_000_000_000)
        try FileManager.default.setAttributes([.modificationDate: earlier], ofItemAtPath: directory.path)

        try fixture.library.mutate(id) { $0.name = "Renamed" }

        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: directory.path)[.modificationDate] as? Date, earlier)
    }

    /// In the order the stored file had them, each after what it followed.
    func testUnreadableFilesKeepTheirPlacesAmongThoseThatMoved() throws {
        let id = try fixture.library.createProject(named: "Places")
        let requests = ["A", "B", "C", "D", "E", "F"].map { RequestItem.http($0) }
        try fixture.library.mutate(id) { document in
            for request in requests {
                try document.insert(.request(request), into: nil)
            }
        }
        for name in ["a", "c", "d", "f"] {
            try fixture.write("{ broken", to: "requests/\(name).json", in: id)
        }
        fixture.library.reload(id)

        try fixture.library.mutate(id) { try $0.moveNode(requests[4].id, to: nil, at: 0) }

        let file = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(fixture.contents("project.json", in: id).utf8)) as? [String: Any])
        XCTAssertEqual(file["rootOrder"] as? [String], ["a", "e", "f", "b", "c", "d"])
    }

    func testUnreadableFilesReserveTheirNamesCaseInsensitively() throws {
        let id = try fixture.library.createProject(named: "Case")
        try fixture.write("{ broken", to: "requests/Health.JSON", in: id)
        fixture.library.reload(id)

        try fixture.library.mutate(id) { try $0.insert(.request(.http("Health")), into: nil) }

        XCTAssertEqual(try fixture.contents("requests/Health.JSON", in: id), "{ broken")
        XCTAssertTrue(fixture.exists("requests/health-2.json", in: id))
    }

    func testUntouchedHandFormattedFilesKeepTheirBytes() throws {
        let id = try fixture.library.createProject(named: "Formatting")
        let request = RequestItem.http("Compact")
        try fixture.library.mutate(id) { try $0.insert(.request(request), into: nil) }
        let compact = #"{"id":"\#(request.id)","name":"Compact","kind":"http","http":{"method":"GET","url":"https://example.com"},"note":"x"}"#
        try fixture.write(compact, to: "requests/compact.json", in: id)
        fixture.library.reload(id)

        try fixture.library.mutate(id) { try $0.insert(.request(.http("Other")), into: nil) }

        XCTAssertEqual(try fixture.contents("requests/compact.json", in: id), compact)
    }

    func testAnExternalEditTheReloadHasNotSeenAbortsTheSave() throws {
        let id = try fixture.library.createProject(named: "Race")
        let request = RequestItem.http("Ping", url: "https://before")
        try fixture.library.mutate(id) { try $0.insert(.request(request), into: nil) }
        let edited = try fixture.contents("requests/ping.json", in: id).replacingOccurrences(of: "https://before", with: "https://external")
        try fixture.write(edited, to: "requests/ping.json", in: id)

        XCTAssertThrowsError(try fixture.library.mutate(id) { try $0.updateRequest(request.id) { $0.name = "Pong" } }) { error in
            XCTAssertEqual(error as? ProjectStorageError, .changedOnDisk("requests/ping.json"))
        }

        XCTAssertEqual(try fixture.contents("requests/ping.json", in: id), edited)
        XCTAssertEqual(fixture.library.document(id)?.request(request.id)?.kind.httpSpec?.url, "https://external")
    }

    func testAPassphraseReadFailureIsReportedAndNeverClearsTheStoredValue() throws {
        let id = try fixture.library.createProject(named: "Certificates")
        let entry = CertificateEntryID()
        try fixture.library.setCertificatePassphrase("hunter2", for: entry, in: id)
        let lockedStore = LockableSecretStore(wrapping: fixture.secrets)
        let locked = fixture.relaunched(secretStore: lockedStore)

        XCTAssertThrowsError(try locked.loadCertificatePassphrase(for: entry, in: id))
        XCTAssertNil(locked.certificatePassphrase(for: entry, in: id))

        lockedStore.isLocked = false
        try locked.updateCertificatePassphrases([CertificateEntryID(): "other"], in: id)
        XCTAssertEqual(try locked.loadCertificatePassphrase(for: entry, in: id), "hunter2")
        try locked.updateCertificatePassphrases([entry: nil], in: id)
        XCTAssertNil(try locked.loadCertificatePassphrase(for: entry, in: id))
    }
}
