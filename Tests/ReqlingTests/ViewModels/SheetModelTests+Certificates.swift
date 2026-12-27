import Foundation
@testable import Reqling
import ReqlingKit
import XCTest

/// The files and Keychain identities Project Settings chooses for client certificates.
extension SheetModelTests {
    func testAKeychainIdentityFollowsAHostChangedInProjectSettingsOnly() throws {
        var entry = ClientCertificateEntry(hostPattern: "a.test", source: .keychainIdentity)
        try fixture.library.mutate(project) { $0.tls.clientCertificates = [entry] }
        let workspace = fixture.component.workspaceState
        workspace.setKeychainIdentity(Data([1]), for: entry, in: project)
        let settings = ProjectSettingsModel(projectID: project, app: fixture.model)
        XCTAssertEqual(settings.keychainIdentities[entry.id], Data([1]))

        entry.hostPattern = "b.test"
        settings.clientCertificates = [entry]
        XCTAssertTrue(settings.save())
        XCTAssertEqual(workspace.keychainIdentity(for: entry, in: project), Data([1]))

        entry.hostPattern = "c.test"
        try fixture.library.mutate(project) { $0.tls.clientCertificates = [entry] }
        settings.name = "Renamed"
        XCTAssertTrue(settings.save())
        XCTAssertNil(workspace.keychainIdentity(for: entry, in: project), "The sheet didn't change it")

        let reopened = ProjectSettingsModel(projectID: project, app: fixture.model)
        XCTAssertNil(reopened.keychainIdentities[entry.id])
        entry.hostPattern = "b.test"
        reopened.clientCertificates = [entry]
        XCTAssertTrue(reopened.save())
        XCTAssertEqual(workspace.keychainIdentity(for: entry, in: project), Data([1]), "Changing it back finds it again")
    }

    func testACertificatesFilesFollowAHostChangedInProjectSettingsOnly() async throws {
        let workspace = fixture.component.workspaceState
        let id = CertificateEntryID()
        let file = workspace.addLocalPath("/certs/client.p12", for: .clientCertificate(id), in: project)
        var entry = ClientCertificateEntry(id: id, hostPattern: "a.test", source: .pkcs12(file))
        let settings = ProjectSettingsModel(projectID: project, app: fixture.model)
        func isRead() -> Bool {
            fixture.model.pathResolver(for: project)?.identityFileURL(for: file, in: .clientCertificate(id)) != nil
        }
        settings.clientCertificates = [entry]
        XCTAssertTrue(settings.save())
        XCTAssertTrue(isRead())

        entry.hostPattern = "b.test"
        try fixture.library.mutate(project) { $0.tls.clientCertificates = [entry] }
        settings.name = "Renamed"
        XCTAssertTrue(settings.save())
        XCTAssertFalse(isRead(), "The sheet didn't change it")

        let reopened = ProjectSettingsModel(projectID: project, app: fixture.model)
        XCTAssertEqual(reopened.describe(file, in: .clientCertificate(id)), "A file chosen for another host")
        let unread = await reopened.refreshStatus(of: entry)
        entry.hostPattern = "c.test"
        reopened.clientCertificates = [entry]
        XCTAssertEqual(reopened.describe(file, in: .clientCertificate(id)), "“client.p12”", "As Done would leave it")
        let missing = await reopened.refreshStatus(of: entry)
        XCTAssertEqual(unread, .problem("A file chosen for another host could not be found on this Mac."))
        XCTAssertEqual(missing, .problem("“client.p12” could not be found on this Mac."), "It's looked for, though this test has none")
        XCTAssertTrue(reopened.save())
        XCTAssertTrue(isRead())
        XCTAssertTrue(workspace.identityFiles.contains("/certs/client.p12"))
    }

    /// The sheet shows no identity for a certificate from a file, as another edit can make one that had an identity.
    func testAHostChangedForACertificateFromAFileTakesNoKeychainIdentity() throws {
        var entry = ClientCertificateEntry(hostPattern: "a.test", source: .keychainIdentity)
        let workspace = fixture.component.workspaceState
        workspace.setKeychainIdentity(Data([1]), for: entry, in: project)
        entry.source = .pkcs12(.relative("client.p12"))
        try fixture.library.mutate(project) { $0.tls.clientCertificates = [entry] }
        let settings = ProjectSettingsModel(projectID: project, app: fixture.model)

        entry.hostPattern = "b.test"
        settings.clientCertificates = [entry]
        XCTAssertTrue(settings.save())

        XCTAssertNil(workspace.keychainIdentity(for: entry, in: project))
    }
}
