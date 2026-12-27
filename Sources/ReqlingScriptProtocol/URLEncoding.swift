import Foundation

/// Percent-encoding for the places a request puts user text.
public enum URLEncoding {
    /// Encodes a query name or value. Valid escapes the user already typed (`%20`) are kept, so encoding happens
    /// exactly once whether or not the text was pre-encoded; `&`, `=`, `+`, and `#` are always escaped.
    public static func queryComponent(_ text: String) -> String {
        var result = ""
        let bytes = Array(text.utf8)
        var index = 0
        while index < bytes.count {
            let byte = bytes[index]
            if byte == UInt8(ascii: "%"), index + 2 < bytes.count, isHex(bytes[index + 1]), isHex(bytes[index + 2]) {
                for escapeByte in bytes[index...(index + 2)] {
                    result.unicodeScalars.append(Unicode.Scalar(escapeByte))
                }
                index += 3
                continue
            }
            if queryAllowed.contains(byte) {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
            index += 1
        }
        return result
    }

    /// `application/x-www-form-urlencoded` encoding: space becomes `+`, everything but `*-._` and alphanumerics is
    /// escaped. Form values are data rather than URL text, so a typed `%` is escaped too.
    public static func formComponent(_ text: String) -> String {
        var result = ""
        for byte in text.utf8 {
            if byte == UInt8(ascii: " ") {
                result += "+"
            } else if isAlphanumeric(byte) || [UInt8(ascii: "*"), UInt8(ascii: "-"), UInt8(ascii: "."), UInt8(ascii: "_")].contains(byte) {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static let unreserved: Set<UInt8> = Set(Array("-._~".utf8))
    private static let queryAllowed: Set<UInt8> = unreserved
        .union(Array("!$'()*,;:@/?".utf8))
        .union((UInt8(ascii: "a")...UInt8(ascii: "z")))
        .union((UInt8(ascii: "A")...UInt8(ascii: "Z")))
        .union((UInt8(ascii: "0")...UInt8(ascii: "9")))

    private static func isHex(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte)
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}
