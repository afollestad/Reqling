import Foundation

/// YAML text with every `*` swapped for a character the text doesn't hold, so Yams reads an alias as a plain scalar.
///
/// Yams hands an alias back as a copy of what it names and hashes a mapping's keys as it composes them, so a few lines
/// of nested aliases in a key would expand to billions of nodes before `YAMLConverter` could count one. No other plain
/// scalar can start with `*`, so libyaml still tells an alias from text. A tag that holds one doesn't read.
struct YAMLAliasText {
    let text: String
    /// `nil` when the text holds no `*`.
    private let mark: Unicode.Scalar?

    init(_ text: String) throws(YAMLError) {
        guard text.utf8.contains(UInt8(ascii: "*")) else {
            self.text = text
            mark = nil
            return
        }
        let privateUse: ClosedRange<UInt32> = 0xE000...0xF8FF
        var used = Set(text.unicodeScalars.lazy.map(\.value).filter(privateUse.contains))
        used.formUnion(Self.escapedScalars(in: text))
        guard let mark = privateUse.first(where: { !used.contains($0) }).flatMap(Unicode.Scalar.init) else {
            throw YAMLError(message: "It holds too many private-use characters.")
        }
        self.text = text.replacingScalar("*", with: mark)
        self.mark = mark
    }

    /// The scalars `\uXXXX` and `\UXXXXXXXX` write, which a double-quoted scalar holds without the text doing so.
    private static func escapedScalars(in text: String) -> Set<UInt32> {
        var scalars: Set<UInt32> = []
        for escape in text.utf8.split(separator: UInt8(ascii: "\\")) {
            let digits = switch escape.first {
            case UInt8(ascii: "u"): 4
            case UInt8(ascii: "U"): 8
            default: 0
            }
            if digits > 0, let value = UInt32(Substring(escape.dropFirst().prefix(digits)), radix: 16) {
                scalars.insert(value)
            }
        }
        return scalars
    }

    /// The name after the `*` when `plain` is an alias, whether or not an anchor has it; `nil` otherwise.
    func aliasName(_ plain: String) -> String? {
        guard let mark, plain.unicodeScalars.first == mark else {
            return nil
        }
        return String(plain.unicodeScalars.dropFirst())
    }

    /// `composed`, text Yams read from this, as it was written.
    func restored(_ composed: String) -> String {
        guard let mark, composed.unicodeScalars.contains(mark) else {
            return composed
        }
        return composed.replacingScalar(mark, with: "*")
    }
}

private extension String {
    func replacingScalar(_ old: Unicode.Scalar, with new: Unicode.Scalar) -> String {
        var result = String.UnicodeScalarView()
        for scalar in unicodeScalars {
            result.append(scalar == old ? new : scalar)
        }
        return String(result)
    }
}
