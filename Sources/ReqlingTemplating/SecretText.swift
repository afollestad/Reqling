import Foundation

/// Finding a secret's value in text that isn't marked secret.
public enum SecretText {
    /// Every way to look, since neither finds all. By characters, an accented letter matches however it's spelled, but a
    /// combining mark after the value makes its last letter another one.
    public static let searches: [String.CompareOptions] = [.caseInsensitive, [.caseInsensitive, .literal]]

    /// Whether `text` holds `value`, ignoring case. Through `NSString`, since `String`'s own search takes over ten times as
    /// long, and a script may set megabytes.
    public static func contains(_ text: String, _ value: String) -> Bool {
        let text = text as NSString
        return searches.contains { text.range(of: value, options: $0).location != NSNotFound }
    }
}
