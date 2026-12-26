import Foundation

extension JSONSerialization {
    /// `jsonObject(with:options:)` for UTF-8 JSON from outside, refusing any nested deeper than
    /// `OrderedJSONParser.maxDepth`. `JSONSerialization` allows 512 levels, but a background thread's stack holds only
    /// about 460 objects being read.
    static func shallowObject(with data: Data, options: ReadingOptions = []) throws -> Any {
        try checkNesting(of: data)
        return try jsonObject(with: data, options: options)
    }

    private static func checkNesting(of data: Data) throws {
        var depth = 0
        var isInString = false
        var isEscaped = false
        for byte in data {
            switch byte {
            case 0:
                // In UTF-16 or UTF-32, which `JSONSerialization` also reads, a byte that looks like a quote may not be.
                throw CocoaError(.fileReadInapplicableStringEncoding)
            case _ where isEscaped:
                isEscaped = false
            case UInt8(ascii: "\\"):
                isEscaped = isInString
            case UInt8(ascii: "\""):
                isInString.toggle()
            case UInt8(ascii: "["), UInt8(ascii: "{"):
                depth += isInString ? 0 : 1
            case UInt8(ascii: "]"), UInt8(ascii: "}"):
                depth -= isInString ? 0 : 1
            default:
                break
            }
            if depth > OrderedJSONParser.maxDepth {
                throw CocoaError(.fileReadCorruptFile)
            }
        }
    }
}
