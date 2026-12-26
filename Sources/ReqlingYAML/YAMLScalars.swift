import Foundation
@_implementationOnly import Yams

/// How a plain scalar's text is typed: YAML 1.2's core schema, the one JSON agrees with. `null`, `~`, and nothing are
/// null; `true` and `false` (and their capitalized spellings) are booleans; decimal, `0o` octal, and `0x` hex integers
/// and decimal floats are numbers, in JSON's grammar; everything else is a string.
enum YAMLScalars {
    /// The tag of a scalar that is always a string, as one in quotes is.
    static let stringTag = Tag.Name.str.rawValue

    /// `tag` is `nil` for a plain scalar without one, so typing can tell `123` from `!!str 123` and `"123"`.
    static func value(of text: String, tag: String?) -> YAMLValue {
        switch tag.map({ ExactText($0) }) {
        case nil: core(text)
        case ExactText(Tag.Name.null.rawValue): .null
        case ExactText(Tag.Name.bool.rawValue): bool(text).map(YAMLValue.bool) ?? .string(text)
        case ExactText(Tag.Name.int.rawValue), ExactText(Tag.Name.float.rawValue): number(text).map(YAMLValue.number) ?? .string(text)
        // `!!str`, quoted and block scalars, the non-specific `!`, and every application tag.
        default: .string(text)
        }
    }

    static func core(_ text: String) -> YAMLValue {
        if ["", "~", "null", "Null", "NULL"].contains(ExactText(text)) {
            return .null
        }
        if let bool = bool(text) {
            return .bool(bool)
        }
        if let number = number(text) {
            return .number(number)
        }
        return .string(text)
    }

    static func bool(_ text: String) -> Bool? {
        switch ExactText(text) {
        case "true", "True", "TRUE": true
        case "false", "False", "FALSE": false
        default: nil
        }
    }

    /// The text as a JSON number (`+1` → `1`, `007` → `7`, `.5` → `0.5`, `2.` → `2`, `0x1F` → `31`); `nil` when the core
    /// schema doesn't read it as one. `.inf` and `.nan` aren't, since JSON has no spelling for them, nor is a hex or
    /// octal integer too large for 64 bits.
    static func number(_ text: String) -> String? {
        var rest = text.utf8[...]
        if rest.starts(with: "0x".utf8) {
            return UInt64(Substring(rest.dropFirst(2)), radix: 16).map(String.init)
        }
        if rest.starts(with: "0o".utf8) {
            return UInt64(Substring(rest.dropFirst(2)), radix: 8).map(String.init)
        }
        var sign = ""
        if let first = rest.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") {
            sign = first == UInt8(ascii: "-") ? "-" : ""
            rest = rest.dropFirst()
        }
        let integer = digits(&rest)
        var fraction = ""
        if rest.first == UInt8(ascii: ".") {
            rest = rest.dropFirst()
            fraction = String(digits(&rest))
        }
        guard !integer.isEmpty || !fraction.isEmpty else {
            return nil
        }
        var exponent = ""
        if let marker = rest.first, marker == UInt8(ascii: "e") || marker == UInt8(ascii: "E") {
            rest = rest.dropFirst()
            var exponentSign = ""
            if let first = rest.first, first == UInt8(ascii: "-") || first == UInt8(ascii: "+") {
                exponentSign = first == UInt8(ascii: "-") ? "-" : ""
                rest = rest.dropFirst()
            }
            let exponentDigits = digits(&rest)
            guard !exponentDigits.isEmpty else {
                return nil
            }
            exponent = "e\(exponentSign)\(exponentDigits)"
        }
        guard rest.isEmpty else {
            return nil
        }
        let trimmed = integer.drop { $0 == "0" }
        return sign + (trimmed.isEmpty ? "0" : String(trimmed)) + (fraction.isEmpty ? "" : ".\(fraction)") + exponent
    }

    /// Whether a string must be quoted to read back as a string: YAML 1.2 would type it, or a YAML 1.1 reader would
    /// (`yes`, `on`, `1_000`, `2024-01-01`, `.inf`), as many still do.
    static func needsQuotes(_ text: String) -> Bool {
        core(text) != .string(text) || Resolver.default.resolveTag(of: Node(text)) != .str
    }

    private static func digits(_ text: inout Substring.UTF8View) -> Substring {
        let digits = text.prefix { (UInt8(ascii: "0")...UInt8(ascii: "9")).contains($0) }
        text = text.dropFirst(digits.count)
        return Substring(digits)
    }
}
