import Foundation

/// A header's name and value as they go out.
public enum HeaderText {
    /// HTTP ignores the space around a value, and the line break that ends a pasted token isn't meant.
    public static func trimmed(_ text: String) -> String {
        text.trimmingCharacters(in: ignored)
    }

    private static let ignored = CharacterSet(charactersIn: " \t\r\n")
}
