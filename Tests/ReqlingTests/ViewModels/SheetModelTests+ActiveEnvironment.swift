@testable import Reqling
import ReqlingKit
import XCTest

/// Which environment is active after Done in the Environments sheet.
extension SheetModelTests {
    func testViewingAnEnvironmentDoesNotActivateIt() throws {
        let production = RequestEnvironment(name: "Production")
        try fixture.library.mutate(project) { $0.environments = [production] }
        let editor = EnvironmentEditorModel(projectID: project, app: fixture.model)
        let active = fixture.model.activeEnvironmentID(for: project)

        editor.selectedID = production.id
        editor.selected.variables = [Variable(key: "host", value: "a")]
        XCTAssertTrue(editor.save())
        XCTAssertEqual(fixture.model.activeEnvironmentID(for: project), active)

        fixture.model.setActiveEnvironment(production.id, for: project)
        editor.selectedID = editor.defaultEnvironment.id
        XCTAssertTrue(editor.save())
        XCTAssertEqual(fixture.model.activeEnvironmentID(for: project), production.id)
    }

    /// As when git brings its file back.
    func testAnActiveEnvironmentDeletedInTheSheetIsNotActiveWhenItComesBack() throws {
        let production = RequestEnvironment(name: "Production")
        try fixture.library.mutate(project) { $0.environments = [production] }
        fixture.model.setActiveEnvironment(production.id, for: project)
        let editor = EnvironmentEditorModel(projectID: project, app: fixture.model)

        editor.removeEnvironment(production.id)
        XCTAssertTrue(editor.save())
        try fixture.library.mutate(project) { $0.environments = [production] }

        XCTAssertEqual(fixture.model.activeEnvironmentID(for: project), editor.defaultEnvironment.id)
    }

    /// As when a branch without its file is checked out for a while.
    func testAnActiveEnvironmentGoneElsewhereStaysActiveWhenItComesBack() throws {
        let production = RequestEnvironment(name: "Production")
        try fixture.library.mutate(project) { $0.environments = [production] }
        fixture.model.setActiveEnvironment(production.id, for: project)
        let editor = EnvironmentEditorModel(projectID: project, app: fixture.model)

        try fixture.library.mutate(project) { $0.environments = [] }
        XCTAssertTrue(editor.save())
        try fixture.library.mutate(project) { $0.environments = [production] }

        XCTAssertEqual(fixture.model.activeEnvironmentID(for: project), production.id)
    }
}
