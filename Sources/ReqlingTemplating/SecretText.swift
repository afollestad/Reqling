import Foundation

/// Finding a secret's value in text that isn't marked secret.
public enum SecretText {
    /// `plainForms`, and as JSON holds them.
    public static func forms(of secret: String) -> Set<String> {
        Set(plainForms(of: secret).flatMap { text in [text] + JSONWriter.all.map { $0.escaped(text) } })
    }

    /// Whether `text` holds any of `secret`'s forms.
    static func holds(_ text: String, _ secret: String) -> Bool {
        // What JSON escapes has a backslash, and takes longer to write than to look for.
        let forms = text.utf8.contains(UInt8(ascii: "\\")) ? forms(of: secret) : plainForms(of: secret)
        return forms.contains { contains(text, $0) }
    }

    /// `secret` as stored, and without the space and line breaks around it, as a header sends it. None that's too short to
    /// count as a secret.
    public static func plainForms(of secret: String) -> Set<String> {
        Set([secret, secret.trimmingCharacters(in: .whitespacesAndNewlines)].filter { $0.count >= VariableLayers.minimumSecretLength })
    }

    /// Every way to look, since neither finds all. By characters, an accented letter matches however it's spelled, but a
    /// combining mark after the value makes its last letter another one.
    public static let searches: [String.CompareOptions] = [.caseInsensitive, [.caseInsensitive, .literal]]

    /// Whether `text` holds `value`, ignoring case.
    public static func contains(_ text: String, _ value: String) -> Bool {
        let text = searchable(text)
        return searches.contains { range(of: value, in: text, options: $0) != nil }
    }

    /// `text` with `mask` wherever a search finds `value`.
    public static func replacing(_ value: String, in text: String, with mask: String) -> String {
        searches.reduce(text) { text, options in
            let source = searchable(text)
            var (result, start) = ("", 0)
            while let found = range(of: value, in: source, from: start, options: options) {
                result += source.substring(with: NSRange(location: start, length: found.location - start)) + mask
                start = found.upperBound
            }
            return start == 0 ? text : result + source.substring(from: start)
        }
    }

    /// Copied, since searching a `String` takes over ten times as long, and one only bridged up to twice, where a script may
    /// set megabytes.
    private static func searchable(_ text: String) -> NSString {
        let units = Array(text.utf16)
        return NSString(characters: units, length: units.count)
    }

    /// The first place from `start` on where `text` holds `value`. Foundation reads the end of a text as a NUL, so it finds a
    /// value ending in one a character past that end, where its own replacing crashes.
    private static func range(of value: String, in text: NSString, from start: Int = 0, options: String.CompareOptions) -> NSRange? {
        let found = text.range(of: value, options: options, range: NSRange(location: start, length: text.length - start))
        return found.length > 0 && found.upperBound <= text.length ? found : nil
    }
}

/// One way of writing text inside a JSON string. All escape quotes, backslashes, and control characters.
private struct JSONWriter {
    /// Characters written as `\u` and four digits though they needn't be.
    var numbered = ""
    var numbersNonASCII = false
    var escapesSlashes = false

    /// As JavaScript writes it; Foundation and PHP; Python; Go; Gson; and .NET.
    static let all = [
        JSONWriter(),
        JSONWriter(escapesSlashes: true),
        JSONWriter(numbersNonASCII: true, escapesSlashes: true),
        JSONWriter(numbersNonASCII: true),
        JSONWriter(numbered: "<>&"),
        JSONWriter(numbered: "<>&'="),
        JSONWriter(numbered: "\"<>&'+`", numbersNonASCII: true)
    ]

    func escaped(_ text: String) -> String {
        var result = ""
        for scalar in text.unicodeScalars {
            if numbered.unicodeScalars.contains(scalar) || (numbersNonASCII && !scalar.isASCII) {
                result += String(scalar).utf16.map { String(format: "\\u%04x", $0) }.joined()
                continue
            }
            switch scalar {
            case "\"", "\\": result += "\\\(scalar)"
            case "/" where escapesSlashes: result += "\\/"
            case "\n": result += "\\n"
            case "\r": result += "\\r"
            case "\t": result += "\\t"
            case "\u{8}": result += "\\b"
            case "\u{C}": result += "\\f"
            case "\0"..<" ": result += String(format: "\\u%04x", scalar.value)
            default: result.unicodeScalars.append(scalar)
            }
        }
        return result
    }
}
