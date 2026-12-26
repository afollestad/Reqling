import Foundation

/// How typed text becomes a request's URL: trimmed, `http://` when it names no scheme, and escaped where
/// `URLComponents` would refuse it. `HTTPRequestBuilder` builds every request's URL through it and `ScriptCookieScope`
/// parses a script's cookie target through it, so `rq.cookies` names the URL a request is sent to; never copy it.
public enum RequestURLText {
    /// The URL's parts, or `nil` when the text is empty or names no host.
    public static func components(_ text: String) -> URLComponents? {
        var text = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            return nil
        }
        if !text.contains("://") {
            text = "http://\(text)"
        }
        text = escapingAroundHost(text)
        guard let components = URLComponents(string: text) ?? URLComponents(string: lenient(text)),
              components.host?.isEmpty == false else {
            return nil
        }
        return components
    }

    /// Escapes what isn't valid before and after the host. Left to `URLComponents`, a part holding one such character has
    /// the `%` of its valid escapes escaped too. The host stays as typed, since `URLComponents` knows international names.
    private static func escapingAroundHost(_ text: String) -> String {
        guard let scheme = text.range(of: "://", options: .literal) else {
            return text
        }
        let scalars = text.unicodeScalars
        let hostEnd = scalars[scheme.upperBound...].firstIndex { "/?#".unicodeScalars.contains($0) } ?? scalars.endIndex
        let userEnd = scalars[scheme.upperBound..<hostEnd].lastIndex(of: "@")
        let hostStart = userEnd ?? scheme.upperBound
        let fragment = scalars[hostEnd...].firstIndex(of: "#") ?? scalars.endIndex
        var result = String(scalars[..<scheme.upperBound])
        if let userEnd {
            result += text.utf8[scheme.upperBound..<userEnd].split(separator: UInt8(ascii: ":"), maxSplits: 1, omittingEmptySubsequences: false)
                .map { escaped($0, allowing: allowedInUserInfo) }.joined(separator: ":")
        }
        result += String(scalars[hostStart..<hostEnd])
        result += escaped(text.utf8[hostEnd..<fragment], allowing: allowedAroundHost)
        if fragment < scalars.endIndex {
            result += "#" + escaped(text.utf8[scalars.index(after: fragment)...], allowing: allowedAroundHost)
        }
        return result
    }

    /// `text` as it goes out in a user name or password, and in the URL past its host, for finding it there.
    public static func escapings(of text: String) -> [String] {
        [allowedInUserInfo, allowedAroundHost].map { escaped(text.utf8, allowing: $0) }
    }

    /// What a user name or password may hold as it is.
    private static let allowedInUserInfo = RequestPathVariables.segmentAllowed.subtracting(":@".utf8)

    /// What a path, query, and fragment may hold as it is.
    private static let allowedAroundHost = RequestPathVariables.segmentAllowed.union("/?".utf8)

    /// `text` with every byte outside `allowed` escaped, a stray `%` included, and valid escapes kept.
    static func escaped(_ text: some Collection<UInt8>, allowing allowed: Set<UInt8>) -> String {
        var result = ""
        var rest = Array(text)[...]
        while let byte = rest.popFirst() {
            if allowed.contains(byte) || (byte == UInt8(ascii: "%") && rest.prefix(2).count { isHex($0) } == 2) {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static func isHex(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
            || (UInt8(ascii: "a")...UInt8(ascii: "f")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "F")).contains(byte)
    }

    /// Escapes characters `URLComponents` rejects (spaces, braces, non-ASCII) while leaving URL syntax alone.
    static func lenient(_ text: String) -> String {
        var result = ""
        for byte in text.utf8 {
            if byte == UInt8(ascii: "%") || allowed.contains(byte) {
                result.unicodeScalars.append(Unicode.Scalar(byte))
            } else {
                result += String(format: "%%%02X", byte)
            }
        }
        return result
    }

    private static let allowed: Set<UInt8> = Set(Array("-._~!$'()*,;:@/?&=+#[]".utf8))
        .union((UInt8(ascii: "a")...UInt8(ascii: "z")))
        .union((UInt8(ascii: "A")...UInt8(ascii: "Z")))
        .union((UInt8(ascii: "0")...UInt8(ascii: "9")))
}
