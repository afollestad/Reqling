import AppKit
@testable import Reqling
import SwiftUI
import XCTest

@MainActor
final class SheetFooterTests: XCTestCase {
    func testEscapeAndReturnLeaveASheet() throws {
        for (cancelTitle, escape) in [("Cancel", "cancel"), (nil, "primary")] {
            XCTAssertEqual(try actions(for: "\u{1B}", keyCode: 53, cancelTitle: cancelTitle), [escape])
            XCTAssertEqual(try actions(for: "\r", keyCode: 36, cancelTitle: cancelTitle), ["primary"])
        }
    }

    /// What pressing a key does in a window holding only the footer.
    private func actions(for key: String, keyCode: UInt16, cancelTitle: String?) throws -> [String] {
        var actions: [String] = []
        let footer = SheetFooter(cancelTitle: cancelTitle) {
            actions.append("cancel")
        } onPrimary: {
            actions.append("primary")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 60), styleMask: [.titled], backing: .buffered, defer: true)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: footer)
        window.contentView?.layoutSubtreeIfNeeded()
        let event = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown,
            location: .zero,
            modifierFlags: [],
            timestamp: 0,
            windowNumber: window.windowNumber,
            context: nil,
            characters: key,
            charactersIgnoringModifiers: key,
            isARepeat: false,
            keyCode: keyCode
        ))
        _ = window.performKeyEquivalent(with: event)
        return actions
    }
}
