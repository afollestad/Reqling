/// The quoting forms cURL commands use: backslash escapes and line continuations, `'…'`, `"…"`, and `$'…'`.
///
/// It reads scalars, not characters, as a shell does: a quote or backslash that a combining mark follows still counts.
struct ShellTokenizer {
    private var scalars: ArraySlice<Unicode.Scalar>
    private var current = ""
    private var inWord = false

    init(_ command: String) {
        scalars = Array(command.unicodeScalars)[...]
    }

    mutating func words() throws(CurlImportError) -> [String] {
        var words: [String] = []
        while let scalar = scalars.popFirst() {
            switch scalar {
            case "\\":
                readEscape()
            case "'":
                try readSingleQuoted()
            case "\"":
                try readDoubleQuoted()
            case "$" where scalars.first == "'":
                scalars.removeFirst()
                try readANSIQuoted()
            case _ where scalar.properties.isWhitespace:
                if inWord {
                    words.append(current)
                    current = ""
                    inWord = false
                }
            default:
                append(scalar)
                inWord = true
            }
        }
        if inWord {
            words.append(current)
        }
        return words
    }

    /// A backslash before a line break continues the line.
    private mutating func readEscape() {
        guard !skipLineBreak(), let escaped = scalars.popFirst() else {
            return
        }
        append(escaped)
        inWord = true
    }

    /// Drops a line break that comes next, a Windows one whole; `false` when none does.
    private mutating func skipLineBreak() -> Bool {
        guard let next = scalars.first, Character(next).isNewline else {
            return false
        }
        scalars.removeFirst()
        if next == "\r", scalars.first == "\n" {
            scalars.removeFirst()
        }
        return true
    }

    private mutating func append(_ scalar: Unicode.Scalar) {
        current.unicodeScalars.append(scalar)
    }

    private mutating func readSingleQuoted() throws(CurlImportError) {
        inWord = true
        guard let end = scalars.firstIndex(of: "'") else {
            throw .unterminatedQuote
        }
        current.unicodeScalars.append(contentsOf: scalars[..<end])
        scalars = scalars[scalars.index(after: end)...]
    }

    private mutating func readDoubleQuoted() throws(CurlImportError) {
        inWord = true
        while let scalar = scalars.popFirst() {
            if scalar == "\"" {
                return
            }
            guard scalar == "\\" else {
                append(scalar)
                continue
            }
            if skipLineBreak() {
                continue
            }
            if let escaped = scalars.first, ["\"", "\\", "$", "`"].contains(escaped) {
                scalars.removeFirst()
                append(escaped)
            } else {
                append(scalar)
            }
        }
        throw .unterminatedQuote
    }

    /// Bash's ANSI-C quoting, which browsers' "Copy as cURL" uses for anything unusual: Chrome writes `!` as `\u0021`,
    /// Firefox writes non-ASCII as `\xHH` or `\uHHHH`.
    ///
    /// `\xHH` and octal escapes are bytes: consecutive ones decode together as UTF-8 (`\xc3\xa9` is "é"), or as
    /// Latin-1 when that fails, which is what Firefox's `\xe9` for "é" means. Unknown escapes keep their backslash,
    /// as in bash.
    private mutating func readANSIQuoted() throws(CurlImportError) {
        inWord = true
        var bytes: [UInt8] = []
        while let scalar = scalars.popFirst() {
            if scalar == "'" {
                flush(&bytes)
                return
            }
            guard scalar == "\\", let escaped = scalars.popFirst() else {
                flush(&bytes)
                append(scalar)
                continue
            }
            if escaped == "x", let value = readNumber(radix: 16, maximumDigits: 2) {
                bytes.append(UInt8(value))
                continue
            }
            if ("0"..."7").contains(escaped) {
                let digit = Int(escaped.value - 0x30)
                bytes.append(UInt8(truncatingIfNeeded: readNumber(radix: 8, maximumDigits: 2, prefix: digit) ?? digit))
                continue
            }
            flush(&bytes)
            switch escaped {
            case "u", "U":
                if let value = readNumber(radix: 16, maximumDigits: escaped == "u" ? 4 : 8) {
                    append(Unicode.Scalar(UInt32(value)) ?? "\u{FFFD}")
                } else {
                    current += "\\\(escaped)"
                }
            case "c":
                if let control = scalars.first, control.isASCII {
                    scalars.removeFirst()
                    append(Unicode.Scalar(UInt8(control.value & 0x1F)))
                } else {
                    current += "\\c"
                }
            case "a": append("\u{07}")
            case "b": append("\u{08}")
            case "e", "E": append("\u{1B}")
            case "f": append("\u{0C}")
            case "n": append("\n")
            case "r": append("\r")
            case "t": append("\t")
            case "v": append("\u{0B}")
            case "\\", "'", "\"", "?": append(escaped)
            default: current += "\\\(escaped)"
            }
        }
        throw .unterminatedQuote
    }

    /// Reads up to `maximumDigits` ASCII digits in `radix` after `prefix`; `nil` when there are none and no prefix.
    private mutating func readNumber(radix: Int, maximumDigits: Int, prefix: Int? = nil) -> Int? {
        var value = prefix
        var count = 0
        while count < maximumDigits, let next = scalars.first, next.isASCII, let digit = Character(next).hexDigitValue, digit < radix {
            scalars.removeFirst()
            value = (value ?? 0) * radix + digit
            count += 1
        }
        return value
    }

    private mutating func flush(_ bytes: inout [UInt8]) {
        guard !bytes.isEmpty else {
            return
        }
        current += String(validating: bytes, as: UTF8.self) ?? String(String.UnicodeScalarView(bytes.map { Unicode.Scalar($0) }))
        bytes.removeAll()
    }
}
