import AppKit
import ReqlingKit
import SwiftUI
import XCTest

@testable import Reqling

/// Undo reaching what the editor is bound to, and never another item's text.
extension CodeTextViewTests {
    func testUndoAndRedoReachTheBinding() {
        for isSingleLine in [true, false] {
            let host = UndoHost()
            let textView = makeTextView(isSingleLine: isSingleLine, text: "a", delegate: host)
            let window = focus(textView)
            defer { window.close() }
            type("b", into: textView, host: host)
            XCTAssertEqual(host.reported.last, "ab")

            host.manager.undo()
            XCTAssertEqual(host.reported.last, "a")
            host.manager.redo()
            XCTAssertEqual(host.reported.last, "ab")
        }
    }

    /// Two folders or projects whose texts match would otherwise share an editor, and with it one's undo history.
    func testEachFolderAndProjectGetsItsOwnEditors() throws {
        let fixture = AppFixture()
        defer { fixture.tearDown() }
        let model = fixture.model
        let folders = try ["A", "B"].map { name in
            model.selection = .project(try fixture.library.createProject(named: name))
            model.newFolder()
            let selection = try XCTUnwrap(model.selection)
            try fixture.library.mutate(selection.projectID) { document in
                try document.updateFolder(try XCTUnwrap(selection.nodeID)) { $0.auth = .bearer(token: "same") }
            }
            return selection
        }
        let hosting = NSHostingView(rootView: DetailPane(model: model))
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 600), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        defer { window.close() }

        func editors(showing selection: SidebarItem) -> [CodeTextView] {
            model.selection = selection
            hosting.layoutSubtreeIfNeeded()
            return hosting.descendants(of: CodeTextView.self)
        }
        for (first, second) in [(folders[0], folders[1]), (.project(folders[0].projectID), .project(folders[1].projectID))] {
            let before = editors(showing: first)
            let after = editors(showing: second)

            XCTAssertEqual(before.map(\.string), after.map(\.string))
            XCTAssertFalse(before.isEmpty)
            XCTAssertTrue(Set(before).isDisjoint(with: after), "\(first)")
        }
    }
}

/// A folder's or project's details, as `ContentView` shows the selection's.
private struct DetailPane: View {
    let model: AppModel

    var body: some View {
        if case .node(let project, let node)? = model.selection, let folder = model.library.document(project)?.folder(node) {
            FolderDetailView(folder: folder, projectID: project, model: model)
        } else if let project = model.selection.flatMap({ model.library.project($0.projectID) }) {
            ProjectDetailView(project: project, model: model)
        }
    }
}

private extension NSView {
    func descendants<View: NSView>(of type: View.Type) -> [View] {
        subviews.flatMap { [$0 as? View].compactMap(\.self) + $0.descendants(of: type) }
    }
}
