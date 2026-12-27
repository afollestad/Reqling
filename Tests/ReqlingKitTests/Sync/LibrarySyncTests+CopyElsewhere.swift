import Foundation
@testable import ReqlingKit
import ReqlingTemplating
import XCTest

/// Someone else's project on a Mac that never synced this person's own with its ID, whose values are in iCloud all the same.
extension LibrarySyncTests {
    func testASharedProjectTakesNoValuesOfYoursThatOnlyAnotherMacSyncs() async throws {
        for label in ["noted", "not noted, as before Reqling did"] {
            let holder = try await makeRepositoryHolder()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            let key = try setSecret("copy's", in: other, id)
            let scope = try setCurrentValue("copy-session", in: other, id)
            await sync([other, mac])
            mac.lifecycle.removeProject(id)
            if label != "noted" {
                mac.sync.store?.update { $0.ownZones = nil }
                mac.transport.fallsShort = true
            }

            await sync([mac])
            _ = try setSecret("for theirs", in: mac, id)
            await sync([mac])
            try mac.library.mutate(id) { $0.items = [] }
            await sync([mac])
            await mac.restart()
            await sync([mac])

            XCTAssertNotNil(mac.library.project(id)?.sharing, label)
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "for theirs", label)
            XCTAssertEqual(mac.library.currentValues.storedValues(in: scope), [:], label)
            await sync([mac, other])
            XCTAssertNil(other.library.project(id)?.sharing, label)
            XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "copy's", label)
        }
    }

    func testASharedProjectAndYoursThatAnotherMacStartsSyncingKeepTheirValuesApart() async throws {
        for label in ["noted", "not noted, as before Reqling did"] {
            let holder = try await makeLaterCopyHolder()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            await sync([other, mac])
            if label != "noted" {
                mac.sync.store?.update { state in
                    state.ownZones = nil
                    state.unreadProjects = []
                }
            }
            _ = try setSecret("for theirs", in: mac, id)
            await sync([mac])
            let scope = try setCurrentValue("their-session", in: mac, id)
            await sync([mac, other])
            XCTAssertEqual(try other.storage.secrets.secrets(for: id), [:], label)
            XCTAssertEqual(other.library.currentValues.storedValues(in: scope), [:], label)
            let key = try setSecret("copy's", in: other, id)
            _ = try setCurrentValue("copy-session", in: other, id)

            await sync([other, mac])
            await mac.restart()
            await sync([mac])

            XCTAssertNotNil(mac.library.project(id)?.sharing, label)
            for (mac, secret, session) in [(mac, "for theirs", "their-session"), (other, "copy's", "copy-session")] {
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], secret, label)
                XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: session)), label)
            }
        }
    }

    func testValuesOfYoursWhoseProjectWasntNotedArentTakenForASharedOne() async throws {
        for cause in ["lost", "lost in the background", "unnoted", "folded"] {
            let holder = try await makeLaterCopyHolder()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            let key = try setSecret("copy's", in: other, id)
            let scope = try setCurrentValue("copy-session", in: other, id)
            await sync([other])

            if cause.hasPrefix("lost") {
                mac.transport.dropsZoneOnce = .project(id)
            } else {
                mac.sync.store?.update { $0.ownZones = nil }
            }
            if cause == "folded" {
                mac.transport.foldsWhole = true
                mac.sync.requestRefetch()
            }
            if cause == "lost in the background" {
                await mac.sync.setActive(false)
                await sync([mac], times: 2)
                await mac.sync.setActive(true)
            }
            await sync([mac])

            XCTAssertNotNil(mac.library.project(id)?.sharing, cause)
            XCTAssertNotEqual(try mac.storage.secrets.secrets(for: id)[key], "copy's", cause)
            XCTAssertEqual(mac.library.currentValues.storedValues(in: scope), [:], cause)
        }
    }

    /// Yours took over the one given to it before, so nothing conflicts with this one.
    func testAValueGivenRightAfterTheUpdateStaysWithTheSharedProject() async throws {
        let holder = try await makeLaterCopyHolder(givingFirst: "first")
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        await sync([other, mac])
        mac.sync.store?.update { $0.ownZones = nil }

        await mac.restart()
        mac.tick()
        let key = try setSecret("for theirs", in: mac, id)
        await sync([mac, other])

        XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "for theirs")
        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "first")
    }

    /// Whether this person leaves it or its owner stops sharing it. Yours took over the values given to it first.
    func testValuesYouGaveASharedProjectDontReachYoursThatArrivesAfterIt() async throws {
        for (leaves, isWhole) in [(false, true), (true, true), (false, false)] {
            let holder = try await makeLaterCopyHolder(givingFirst: "first")
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            await sync([other, mac])
            let key = try setSecret("later", in: mac, id)
            let scope = try setCurrentValue("later-session", in: mac, id)
            mac.lifecycle.workspace.updateProject(id) { $0.certificateHosts["chosen"] = "api" }
            // One the shared project has nothing for, so nothing sent from here would find it.
            let staging = RequestEnvironment(name: "Staging")
            let stagingScope = CurrentValueScope.environment(id, staging.id)
            try other.library.mutate(id) { $0.environments.append(staging) }
            other.library.currentValues.apply(["session": .value(TemplateVariable(value: "yours"))], in: stagingScope)
            await sync([other, mac])

            if leaves {
                try mac.lifecycle.deleteProject(id)
            } else {
                cloud.stopSharing(.project(id))
            }
            await sync([mac])
            if isWhole {
                mac.sync.requestRefetch()
            } else {
                try other.library.mutate(id) { $0.name = "Edited" }
            }
            await sync([other, mac], times: 1)
            XCTAssertEqual(mac.sync.store?.state.needsRefetch, false, "\(leaves) \(isWhole)")
            XCTAssertEqual(mac.lifecycle.workspace.projectState(id).certificateHosts, leaves ? [:] : ["chosen": "api"])
            await mac.restart()
            await sync([mac, other])

            for mac in [mac, other] {
                XCTAssertNil(try XCTUnwrap(mac.library.project(id)).sharing, "\(leaves) \(isWhole)")
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "first", "\(leaves) \(isWhole)")
                let values = [scope, stagingScope].map { mac.library.currentValues.values(in: $0)["session"] }
                XCTAssertEqual(values, ["their-session", "yours"].map { CurrentVariable.value(TemplateVariable(value: $0)) }, "\(leaves) \(isWhole)")
            }
        }
    }

    /// CloudKit sends by itself, so a value can be on its way before this Mac hears that yours syncs.
    func testAValueSentBeforeYoursIsFetchedStaysWithTheSharedProject() async throws {
        let holder = try await makeLaterCopyHolder()
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        let key = try setSecret("yours", in: other, id)
        let scope = try setCurrentValue("your-session", in: other, id)
        await sync([other])

        mac.tick()
        _ = try setSecret("for theirs", in: mac, id)
        _ = try setCurrentValue("their-session", in: mac, id)
        var asked = false
        mac.sync.onLocalChange = { asked = true }
        await mac.transport.sendChanges()
        XCTAssertTrue(asked)
        await sync([mac, other])

        for (mac, secret, session) in [(mac, "for theirs", "their-session"), (other, "yours", "your-session")] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], secret)
            XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: session)))
        }
    }

    /// Set to something else and back on your other Mac, it's a new version of what this one last synced.
    func testAValueThatConflictsWithAnUnchangedOneStillGoesOut() async throws {
        for losesFetch in [false, true] {
            let (mac, home) = try await makeParticipant()
            defer { mac.cleanUp() }
            let id = try await share(with: mac)
            let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
            defer { other.cleanUp() }
            await other.sync.start()
            _ = try setSecret("first", in: mac, id)
            let scope = try setCurrentValue("first-session", in: mac, id)
            await sync([mac, other])
            for value in ["second", "first"] {
                other.tick()
                _ = try setSecret(value, in: other, id)
                _ = try setCurrentValue("\(value)-session", in: other, id)
                await other.sync.syncNow()
            }

            mac.tick()
            let key = try setSecret("mine", in: mac, id)
            _ = try setCurrentValue("my-session", in: mac, id)
            await mac.transport.sendChanges()
            mac.transport.dropsZoneOnce = losesFetch ? .personal(id) : nil
            await sync([mac, other])

            for mac in [mac, other] {
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine", "\(losesFetch)")
                XCTAssertEqual(mac.library.currentValues.values(in: scope)["session"], .value(TemplateVariable(value: "my-session")))
            }
        }
    }

    func testAWaitingConflictNeverUndoesANewerValue() async throws {
        for losesFetch in [false, true] {
            let (mac, home) = try await makeParticipant()
            defer { mac.cleanUp() }
            let id = try await share(with: mac)
            let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
            defer { other.cleanUp() }
            await other.sync.start()
            _ = try setSecret("first", in: mac, id)
            await sync([mac, other])
            _ = try setSecret("second", in: other, id)
            await other.sync.syncNow()
            mac.tick()
            let key = try setSecret("mine", in: mac, id)
            await mac.transport.sendChanges()
            other.tick()
            _ = try setSecret("latest", in: other, id)
            await other.sync.syncNow()

            mac.transport.dropsZoneOnce = losesFetch ? .personal(id) : nil
            await sync([mac, other])

            for mac in [mac, other] {
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "latest", "\(losesFetch)")
            }
        }
    }

    /// CloudKit can report a conflict once a fetch has brought the same record, and never brings back this Mac's own save.
    func testAConflictReportedLateNeverUndoesTheSaveAfterIt() async throws {
        let (mac, home) = try await makeParticipant()
        defer { mac.cleanUp() }
        let id = try await share(with: mac)
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer { other.cleanUp() }
        await other.sync.start()
        _ = try setSecret("first", in: mac, id)
        await sync([mac, other])
        _ = try setSecret("second", in: other, id)
        await other.sync.syncNow()
        let environment = try XCTUnwrap(mac.library.document(id)).defaultEnvironment.id
        let theirs = try XCTUnwrap(home.record(LibraryRecordCoder.secretsRecordID(id, environment)))
        mac.tick()
        let key = try setSecret("mine", in: mac, id)

        await mac.transport.fetchChanges()
        mac.sync.transport(didSend: [.conflict(theirs.id, server: theirs)])
        await mac.transport.sendChanges()
        mac.sync.transportDidFinishFetching(wasWhole: false)

        XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "mine")
        XCTAssertEqual(home.record(theirs.id)?.secrets.map { Array($0.values) }, ["mine"])
    }

    /// iCloud brings the values, then the project, whose own then conflict with them before anything is fetched again.
    func testValuesThatArriveBeforeTheirSharedProjectKeepSyncing() async throws {
        let (mac, home) = try await makeParticipant()
        defer { mac.cleanUp() }
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        defer { other.cleanUp() }
        await other.sync.start()
        let id = try await share(with: mac)
        let key = try setSecret("first", in: mac, id)
        await sync([mac])

        await other.transport.fetchChanges()
        await other.sharedTransport?.fetchChanges()
        await other.transport.sendChanges()
        await sync([other])
        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "first")
        mac.tick()
        _ = try setSecret("later", in: mac, id)
        await sync([mac, other])

        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "later")
    }

    func testASecretYouGaveASharedProjectNeverReplacesYoursInAnEnvironmentThatArrivesLater() async throws {
        let holder = try await makeLaterCopyHolder()
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        let secret = Variable(key: "key", value: "", isSecret: true)
        let staging = RequestEnvironment(name: "Staging", variables: [secret])
        let key = SecretKey.variable(secret.id, in: staging.id)
        for library in [macA.library, other.library] {
            try library.mutate(id) { $0.environments.append(staging) }
        }
        try other.library.setSecretValues([key: "yours"], in: id)
        await sync([macA, other, mac])
        try mac.library.setSecretValues([key: "for theirs"], in: id)
        cloud.stopSharing(.project(id))
        await sync([mac])
        XCTAssertNil(mac.library.project(id))

        try other.library.mutate(id) { document in
            document.name = "Edited"
            document.defaultEnvironment.variables.append(Variable(key: "added", value: "1"))
        }
        await sync([other, mac], times: 1)
        try other.library.mutate(id) { $0.environments[0].variables.append(Variable(key: "added", value: "1")) }
        await sync([other, mac], times: 1)
        mac.tick()
        try mac.library.mutate(id) { $0.auth = .bearer(token: "a") }
        await sync([mac, other])

        for mac in [mac, other] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "yours")
        }
    }

    func testASecretYouGaveASharedProjectNeverReplacesYoursStillToBeSent() async throws {
        let holder = try await makeLaterCopyHolder()
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        await sync([other, mac])
        _ = try setSecret("for theirs", in: mac, id)
        cloud.stopSharing(.project(id))
        await sync([mac])
        XCTAssertNil(mac.library.project(id))

        other.tick()
        let key = try setSecret("yours", in: other, id)
        mac.sync.requestRefetch()
        await sync([mac], times: 1)
        mac.tick()
        try mac.library.mutate(id) { $0.auth = .bearer(token: "a") }
        await sync([mac, other])

        for mac in [mac, other] {
            XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "yours")
        }
    }

    func testLosingASharedProjectLeavesTheValuesYoursTookOverOnAnotherMac() async throws {
        let holder = try await makeLaterCopyHolder(givingFirst: "for theirs")
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        await sync([other, mac])
        XCTAssertEqual(try other.storage.secrets.secrets(for: id).values.sorted(), ["for theirs"])

        cloud.stopSharing(.project(id))
        await sync([mac])

        XCTAssertNil(mac.library.project(id))
        XCTAssertTrue(holder.home.zones.contains(.personal(id)))
    }

    func testYoursStaysAsItWasOnceTheSharedProjectOnAnotherMacIsGone() async throws {
        let holder = try await makeRepositoryHolder()
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        let key = try setSecret("copy's", in: other, id)
        await sync([other, mac])
        mac.lifecycle.removeProject(id)
        await sync([mac])
        XCTAssertNotNil(mac.library.project(id)?.sharing)

        cloud.stopSharing(.project(id))
        await sync([mac])
        try other.library.mutate(id) { $0.name = "Edited" }
        await sync([other, mac])
        mac.sync.requestRefetch()
        await sync([mac, other])

        XCTAssertNil(mac.library.project(id), "It was removed from this Mac")
        XCTAssertTrue(holder.home.zones.contains(.personal(id)))
        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "copy's")
    }

    /// The engine never brings back what this Mac itself sent, so only a whole fetch notes that.
    func testLosingASharedProjectLeavesTheValuesOfYoursJustSentFromThisMac() async throws {
        let holder = try await makeCopyHolder()
        defer { holder.cleanUp() }
        _ = try await giveTheCopyValues(holder)
        holder.mac.sync.store?.update { $0.ownZones = [] }

        cloud.stopSharing(.project(holder.id))
        await sync([holder.mac])

        XCTAssertTrue(holder.home.zones.contains(.personal(holder.id)))
    }

    /// As after its share ended.
    func testDeletingWhatIsLeftOfASharedProjectLeavesYoursOnYourOtherMac() async throws {
        let holder = try await makeLaterCopyHolder()
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        await sync([other, mac])
        mac.sync.sharedSync?.requestRefetch()
        cloud.stopSharing(.project(id))
        await sync([mac])
        XCTAssertNil(try XCTUnwrap(mac.library.project(id)).sharing)

        try mac.lifecycle.deleteProject(id)
        await sync([mac, other])

        XCTAssertNotNil(other.library.project(id))
    }

    func testValuesYouGaveASharedProjectSyncOnceYoursIsGoneEverywhere() async throws {
        for fetchesWhole in [false, true] {
            let holder = try await makeRepositoryHolder()
            defer { holder.cleanUp() }
            let (mac, other, id) = (holder.mac, holder.other, holder.id)
            _ = try setSecret("copy's", in: other, id)
            await sync([other, mac])
            mac.lifecycle.removeProject(id)
            await sync([mac])
            let key = try setSecret("for theirs", in: mac, id)
            await sync([mac])

            try other.lifecycle.deleteProject(id)
            await sync([other])
            if fetchesWhole {
                mac.sync.requestRefetch()
            }
            await sync([mac, other])

            for mac in [mac, other] {
                XCTAssertNotNil(mac.library.project(id)?.sharing)
                XCTAssertEqual(try mac.storage.secrets.secrets(for: id)[key], "for theirs", "\(fetchesWhole)")
            }
            XCTAssertEqual(mac.sync.store?.state.needsRefetch, false, "\(fetchesWhole)")
        }
    }

    func testValuesYouGiveASharedProjectSyncAfterYoursThatNeverDid() async throws {
        let holder = try await makeCopyHolder(in: "Repo")
        defer { holder.cleanUp() }
        let (mac, other, id) = (holder.mac, holder.other, holder.id)
        mac.lifecycle.removeProject(id)
        await sync([mac])
        XCTAssertNotNil(mac.library.project(id)?.sharing)

        let key = try setSecret("for theirs", in: mac, id)
        await sync([mac, other])

        XCTAssertEqual(try other.storage.secrets.secrets(for: id)[key], "for theirs")
    }

    /// A participant's two Macs: `mac` has only the project shared with them, and `other` a copy of their own that it has
    /// yet to sync. `secret`, and a session, are given to the shared project before.
    private func makeLaterCopyHolder(givingFirst secret: String? = nil) async throws -> CopyHolder {
        let (mac, home) = try await makeParticipant()
        let id = try await share(with: mac)
        XCTAssertNotNil(mac.library.project(id)?.sharing)
        if let secret {
            _ = try setSecret(secret, in: mac, id)
            _ = try setCurrentValue("their-session", in: mac, id)
            await sync([mac])
        }
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        _ = try copyProject(id, to: other, in: "Projects")
        await other.sync.start()
        return CopyHolder(mac: mac, other: other, home: home, id: id)
    }

    /// A participant's two Macs: `mac` holds a copy of their own, in a repository, of the project now shared with them, and
    /// `other` syncs one.
    private func makeRepositoryHolder() async throws -> CopyHolder {
        let (mac, home) = try await makeParticipant()
        let other = try SyncTestMac(cloud: home, sharingFrom: cloud)
        await other.sync.start()
        let id = try await shareProject()
        _ = try copyProject(id, to: mac, in: "Repo")
        _ = try copyProject(id, to: other, in: "Projects")
        await sync([other, mac], times: 1)
        cloud.share(.project(id), with: Self.participantAccount)
        await sync([other, mac], times: 1)
        XCTAssertTrue(home.zones.contains(.project(id)))
        XCTAssertNil(mac.library.project(id)?.sharing)
        return CopyHolder(mac: mac, other: other, home: home, id: id)
    }
}
