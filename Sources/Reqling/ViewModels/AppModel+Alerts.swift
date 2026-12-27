import Foundation

/// The alerts for what failed and what was lost with it.
extension AppModel {
    /// Says that an edit is lost, after any the alert already names: a folder's auth and its scripts can go at once.
    func sayDiscarded(_ message: String) {
        alert = AppAlert(title: Self.discardedTitle, message: [discardedMessage, message].compactMap(\.self).joined(separator: "\n\n"))
    }

    /// Says that a command failed, with any edit lost on the way to it, whose alert this one replaces unseen: deleting
    /// an item leaves it first.
    func sayFailed(_ title: String, _ error: any Error) {
        let lost = discardedMessage.map { "Unsaved changes were discarded. \($0)" }
        alert = AppAlert(title: title, message: [error.localizedDescription, lost].compactMap(\.self).joined(separator: "\n\n"))
    }

    private static let discardedTitle = "Unsaved Changes Discarded"

    /// What the alert that's up says is lost.
    private var discardedMessage: String? {
        alert.flatMap { $0.title == Self.discardedTitle ? $0.message : nil }
    }

    /// Runs a library edit, turning failures into an alert.
    @discardableResult
    func perform<Result>(_ title: String, _ body: () throws -> Result) -> Result? {
        do {
            return try body()
        } catch {
            sayFailed(title, error)
            return nil
        }
    }
}
