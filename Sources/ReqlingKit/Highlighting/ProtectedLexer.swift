import Foundation

/// Finds the comments and strings in a source, whose text no other rule may color, in one left-to-right pass: a mark
/// inside a string (`"http://x"`) opens nothing, and the longest wins where two open at once.
///
/// Reads each character a fixed number of times, where a regex would search on from every mark that nothing closes.
struct ProtectedLexer {
    enum Rule {
        /// From `open` to the next `close`, across lines.
        case block(open: String, close: String, SyntaxRole)
        /// From a quote to the next one that no backslash escapes, across lines. A backslash right before a line break
        /// leaves it unclosed.
        case string(quote: Unicode.Scalar)
        /// From `#` to its line's end.
        case comment
        /// `comment`, only at a line's start or after a blank, so `/#anchor` stays plain.
        case yamlComment
        /// A string on one line, opened only where a value starts (a line's indentation, `: `, `- `, `[`, `{`, `,`), so
        /// `don't` and a block scalar's apostrophes stay plain. A single quote is escaped by doubling it.
        case yamlString(quote: Unicode.Scalar)
    }

    private let text: [UInt16]
    private let rules: [Rule]
    /// Up to where nothing each rule opens is closed, as a search from an earlier mark found. That holds for a string's
    /// later quotes too: each was escaped as that search read it, so a search from one reads the same pairs.
    private var unclosed: [Int]

    init(_ source: String, rules: [Rule]) {
        text = Array(source.utf16)
        self.rules = rules
        unclosed = Array(repeating: 0, count: rules.count)
    }

    mutating func tokens() -> [SyntaxToken] {
        var tokens: [SyntaxToken] = []
        var offset = 0
        while offset < text.count {
            var end = offset
            var role = SyntaxRole.comment
            for index in rules.indices {
                if let found = self.end(of: index, from: offset), found > end {
                    end = found
                    role = rules[index].role
                }
            }
            guard end > offset else {
                offset += 1
                continue
            }
            tokens.append(SyntaxToken(range: NSRange(location: offset, length: end - offset), role: role))
            offset = end
        }
        return tokens
    }

    /// Where what the rule at `index` opens at `offset` ends, or `nil` when it opens nothing there.
    private mutating func end(of index: Int, from offset: Int) -> Int? {
        switch rules[index] {
        case .block(let open, let close, _):
            guard holds(open, at: offset), offset >= unclosed[index] else {
                return nil
            }
            var candidate = offset + open.utf16.count
            while candidate < text.count {
                if holds(close, at: candidate) {
                    return candidate + close.utf16.count
                }
                candidate += 1
            }
            unclosed[index] = text.count
            return nil
        case .string(let quote):
            return text[offset] == UInt16(ascii: quote) ? closingQuote(of: index, UInt16(ascii: quote), from: offset, onOneLine: false) : nil
        case .comment:
            return text[offset] == UInt16(ascii: "#") ? lineEnd(from: offset) : nil
        case .yamlComment:
            guard text[offset] == UInt16(ascii: "#"), isLineStart(offset) || Self.isBlank(text[offset - 1]) else {
                return nil
            }
            return lineEnd(from: offset)
        case .yamlString(let quote):
            guard text[offset] == UInt16(ascii: quote), isYAMLValueStart(offset) else {
                return nil
            }
            return quote == "'" ? closingSingleQuote(from: offset) : closingQuote(of: index, UInt16(ascii: quote), from: offset, onOneLine: true)
        }
    }

    private mutating func closingQuote(of index: Int, _ quote: UInt16, from start: Int, onOneLine: Bool) -> Int? {
        guard start >= unclosed[index] else {
            return nil
        }
        var offset = start + 1
        while offset < text.count {
            let unit = text[offset]
            if unit == quote {
                return offset + 1
            }
            if unit == UInt16(ascii: "\\") {
                offset += 1
                guard offset < text.count, !Self.isLineBreak(text[offset]) else {
                    break
                }
            } else if onOneLine, unit == UInt16(ascii: "\n") {
                break
            }
            offset += 1
        }
        unclosed[index] = offset
        return nil
    }

    /// Needs no note of what's unclosed: only runs of an even number of quotes follow on the line then, and a string
    /// opened at one ends within it.
    private func closingSingleQuote(from start: Int) -> Int? {
        var offset = start + 1
        while offset < text.count, text[offset] != UInt16(ascii: "\n") {
            if text[offset] == UInt16(ascii: "'") {
                guard offset + 1 < text.count, text[offset + 1] == UInt16(ascii: "'") else {
                    return offset + 1
                }
                offset += 1
            }
            offset += 1
        }
        return nil
    }

    private func holds(_ mark: String, at offset: Int) -> Bool {
        var position = offset
        for unit in mark.utf16 {
            guard position < text.count, text[position] == unit else {
                return false
            }
            position += 1
        }
        return true
    }

    private func lineEnd(from offset: Int) -> Int {
        text[offset...].firstIndex(where: Self.isLineBreak) ?? text.count
    }

    private func isLineStart(_ offset: Int) -> Bool {
        offset == 0 || Self.isLineBreak(text[offset - 1])
    }

    private func isYAMLValueStart(_ offset: Int) -> Bool {
        var start = offset
        while start > 0, Self.isBlank(text[start - 1]) {
            start -= 1
        }
        if isLineStart(start) {
            return true
        }
        switch text[start - 1] {
        case UInt16(ascii: "["), UInt16(ascii: "{"), UInt16(ascii: ","): return true
        case UInt16(ascii: ":"), UInt16(ascii: "?"), UInt16(ascii: "-"): return start < offset
        default: return false
        }
    }

    private static func isBlank(_ unit: UInt16) -> Bool {
        unit == UInt16(ascii: " ") || unit == UInt16(ascii: "\t")
    }

    /// As a regex's `.` and `$` have it.
    private static func isLineBreak(_ unit: UInt16) -> Bool {
        (0x0A...0x0D).contains(unit) || unit == 0x85 || unit == 0x2028 || unit == 0x2029
    }
}

extension ProtectedLexer.Rule {
    var role: SyntaxRole {
        switch self {
        case .block(_, _, let role): role
        case .string, .yamlString: .string
        case .comment, .yamlComment: .comment
        }
    }
}

private extension UInt16 {
    init(ascii scalar: Unicode.Scalar) {
        self.init(UInt8(ascii: scalar))
    }
}
