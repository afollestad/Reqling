import Foundation
import ReqlingKit
import XCTest

@testable import Reqling

@MainActor
extension SheetModelTests {
    func testDoneKeepsSecretsTheKeychainRefusedWhenTheSheetOpened() throws {
        let keychain = LockableSecretStore()
        let launched = AppFixture(secretStore: keychain)
        defer { launched.tearDown() }
        launched.model.createProject(named: "Locked")
        let project = try XCTUnwrap(launched.model.selection?.projectID)
        try launched.library.mutate(project) { document in
            document.defaultEnvironment.variables = ["renamed", "shown", "retyped"].map { Variable(key: $0, value: "s3cr3t", isSecret: true) }
        }
        keychain.isLocked = true
        let relaunched = AppFixture(profile: launched.profile, secretStore: keychain)
        defer { relaunched.tearDown() }
        let editor = EnvironmentEditorModel(projectID: project, app: relaunched.model)
        XCTAssertEqual(editor.defaultEnvironment.variables.map(\.value), ["", "", ""])
        editor.defaultEnvironment.variables[0].key = "token"
        editor.defaultEnvironment.variables[1].isSecret = false
        editor.defaultEnvironment.variables[2].value = "new"
        keychain.isLocked = false

        XCTAssertTrue(editor.save())

        let saved = try XCTUnwrap(relaunched.library.document(project)).defaultEnvironment.variables
        XCTAssertEqual(saved.map(\.key), ["token", "shown", "retyped"])
        XCTAssertEqual(saved.map(\.value), ["s3cr3t", "s3cr3t", "new"])
        XCTAssertEqual(saved.map(\.isSecret), [true, true, true], "A value the sheet never showed stays out of the file")
    }

    /// The Keychain still refuses at Done, so nothing but the sheet knows that these blanks aren't the values.
    func testASecretTheKeychainRefusedIsNeitherCopiedNorMadePlain() throws {
        let keychain = LockableSecretStore()
        let launched = AppFixture(secretStore: keychain)
        defer { launched.tearDown() }
        launched.model.createProject(named: "Locked")
        let project = try XCTUnwrap(launched.model.selection?.projectID)
        let secret = Variable(key: "token", value: "s3cr3t", isSecret: true)
        try launched.library.mutate(project) { $0.defaultEnvironment.variables = [secret] }
        try launched.library.mutateGlobalEnvironment { $0.variables = [Variable(key: "shared", value: "s3cr3t", isSecret: true)] }
        keychain.isLocked = true
        let relaunched = AppFixture(profile: launched.profile, secretStore: keychain)
        defer { relaunched.tearDown() }
        let editor = EnvironmentEditorModel(projectID: project, app: relaunched.model)

        for environment in editor.allEnvironments {
            editor.selectedID = environment.id
            XCTAssertNotNil(editor.selectedIssue)
            editor.duplicateEnvironment(environment.id)
        }
        XCTAssertEqual(editor.environments, [])
        editor.defaultEnvironment.variables[0].isSecret = false
        editor.globalEnvironment.variables[0].isSecret = false
        XCTAssertTrue(editor.save())

        keychain.isLocked = false
        relaunched.library.reloadSecretsIfUnread(for: project)
        XCTAssertEqual(relaunched.library.document(project)?.defaultEnvironment.variables, [secret])
        XCTAssertEqual(relaunched.library.globalEnvironment.variables.map(\.value), ["s3cr3t"])
        XCTAssertEqual(relaunched.library.globalEnvironment.variables.map(\.isSecret), [true])
    }

    func testDoneBringsBackNoBlankForASecretRemovedMeanwhile() throws {
        let keychain = LockableSecretStore()
        let launched = AppFixture(secretStore: keychain)
        defer { launched.tearDown() }
        launched.model.createProject(named: "Locked")
        let project = try XCTUnwrap(launched.model.selection?.projectID)
        func secret(_ key: String) -> Variable {
            Variable(key: key, value: "s3cr3t", isSecret: true)
        }
        let plain = Variable(key: "host", value: "api.test")
        try launched.library.mutate(project) { document in
            document.defaultEnvironment.variables = [secret("token")]
            document.environments = [
                RequestEnvironment(name: "Renamed", variables: [secret("key"), plain]),
                RequestEnvironment(name: "Left Alone", variables: [secret("key")])
            ]
        }
        keychain.isLocked = true
        let relaunched = AppFixture(profile: launched.profile, secretStore: keychain)
        defer { relaunched.tearDown() }
        let editor = EnvironmentEditorModel(projectID: project, app: relaunched.model)
        editor.defaultEnvironment.variables[0].key = "bearer"
        let renamed = try XCTUnwrap(editor.environments.firstIndex { $0.name == "Renamed" })
        editor.environments[renamed].name = "Staging"
        try relaunched.library.mutate(project) { document in
            document.defaultEnvironment.variables = []
            document.environments = []
        }

        XCTAssertTrue(editor.save())

        let saved = try XCTUnwrap(relaunched.library.document(project))
        XCTAssertEqual(saved.defaultEnvironment.variables, [])
        XCTAssertEqual(saved.environments.map(\.name), ["Staging"])
        XCTAssertEqual(saved.environments.first?.variables, [plain])
    }

    func testASecretTurnedOffInTheSheetStaysOffWhenItsVariableChangedMeanwhile() throws {
        let secret = Variable(key: "HOST", value: "api.test", isSecret: true)
        try fixture.library.mutate(project) { $0.defaultEnvironment.variables = [secret] }
        let editor = EnvironmentEditorModel(projectID: project, app: fixture.model)
        editor.defaultEnvironment.variables[0].isSecret = false
        try fixture.library.mutate(project) { $0.defaultEnvironment.variables[0].key = "API_HOST" }

        XCTAssertTrue(editor.save())

        let saved = Variable(id: secret.id, key: "API_HOST", value: "api.test")
        XCTAssertEqual(fixture.library.document(project)?.defaultEnvironment.variables, [saved])
    }

    func testDoneTakesFromTheSheetOnlyWhatItChanged() throws {
        let opened = ["HOST", "PORT", "PATH"].map { Variable(key: $0, value: "old") }
        try fixture.library.mutate(project) { $0.defaultEnvironment.variables = opened }
        let editor = EnvironmentEditorModel(projectID: project, app: fixture.model)
        editor.defaultEnvironment.variables[0].isEnabled = false
        editor.defaultEnvironment.variables[1].key = "PORT_2"
        editor.defaultEnvironment.variables[2].value = "typed"
        let changed = opened.map { Variable(id: $0.id, key: "PROD_" + $0.key, value: "prod", isEnabled: $0.key == "HOST") }
        try fixture.library.mutate(project) { $0.defaultEnvironment.variables = changed }

        XCTAssertTrue(editor.save())

        XCTAssertEqual(fixture.library.document(project)?.defaultEnvironment.variables, [
            Variable(id: opened[0].id, key: "PROD_HOST", value: "prod", isEnabled: false),
            Variable(id: opened[1].id, key: "PORT_2", value: "prod", isEnabled: false),
            Variable(id: opened[2].id, key: "PROD_PATH", value: "typed", isEnabled: false)
        ])
    }
}
