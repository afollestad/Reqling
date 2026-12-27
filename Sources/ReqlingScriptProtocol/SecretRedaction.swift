import Foundation
import ReqlingTemplating

/// Masks a run's secret values in text that no masked resolution produced: URLSession and Security error messages,
/// and the final URL after redirects. It covers each secret as stored and as resolved, as JSON holds it, in the encodings
/// a URL gives it, and, for one that reads as a URL or a bare hostname, its host (a TLS error quotes just the host).
///
/// Matching ignores case, since URLs come back with their hosts lower-cased. Values shorter than
/// `VariableLayers.minimumSecretLength` are left alone, as the scripts' leak guard leaves them.
public struct SecretRedaction: Sendable {
    /// Longest first, so a secret inside another is masked whole.
    public let values: [String]
    /// The secrets as stored, as resolved, and as JSON holds both, for matching decoded URL components.
    public let plainValues: [String]
    /// Indexed after `values`; empty unless asked for.
    private let base64Cores: [Base64Core]
    /// Where each ASCII value in `values` may start, by its first three characters lower-cased (`startKey`): `apply`
    /// scans a text once for them rather than searching it once per value, which thousands of values (a stream script
    /// that makes a new one secret on every event) would make slow.
    private let asciiStarts: [UInt64: [Int]]
    /// The same for `base64Cores`, whose case counts.
    private let coreStarts: [UInt64: [Int]]
    /// The values that aren't ASCII, which case folding can match in ways no ASCII scan sees: searched for in every text.
    private let otherValues: [Int]
    /// More UTF-16 units than any value takes in a text, where one can be spelled with more than it has here.
    private let reach: Int

    /// Masks `secrets` as given, with their encodings and hosts. `coveringBase64` masks them inside base64 text too, as a
    /// server echoes a Basic `Authorization` header, whatever they were joined with.
    public init(secrets: some Sequence<String>, coveringBase64: Bool = false) {
        let secrets = Set(secrets)
        let plainValues = Set(secrets.flatMap(SecretText.forms))
        var values = plainValues
        for value in Set(secrets.flatMap(SecretText.plainForms)) {
            values.formUnion(RequestURLText.escapings(of: value))
            values.insert(URLEncoding.queryComponent(value))
            values.insert(URLEncoding.formComponent(value))
            values.formUnion([.urlPathAllowed, Self.keptByJavaScript, Self.unreserved].compactMap(value.addingPercentEncoding))
            if let host = Self.host(in: value) {
                values.insert(host)
            }
        }
        let sorted = values.filter { $0.count >= VariableLayers.minimumSecretLength }.sorted { $0.count > $1.count }
        self.values = sorted
        self.plainValues = plainValues.sorted { $0.count > $1.count }
        var asciiStarts: [UInt64: [Int]] = [:]
        var otherValues: [Int] = []
        base64Cores = coveringBase64 ? self.plainValues.flatMap(Base64Core.all(of:)) : []
        coreStarts = Dictionary(grouping: base64Cores.indices) { [base64Cores] index in
            let units = Array(base64Cores[index].text.utf16.prefix(3))
            return Self.key(units[0], units[1], units[2])
        }
        for (index, value) in sorted.enumerated() {
            let units = Array(value.utf16)
            if units.count >= 3, units.allSatisfy({ $0 < 0x80 }) {
                asciiStarts[Self.startKey(units[0], units[1], units[2]), default: []].append(index)
            } else {
                otherValues.append(index)
            }
        }
        self.asciiStarts = asciiStarts
        self.otherValues = otherValues
        reach = 4 * ((sorted + base64Cores.map(\.text)).map(\.utf16.count).max() ?? 0) + 16
    }

    /// What `encodeURIComponent` leaves as it is.
    private static let keptByJavaScript = unreserved.union(CharacterSet(charactersIn: "!'()*"))
    /// What every encoder may leave as it is (RFC 3986).
    private static let unreserved = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")

    /// `url` with every path segment and query value that decodes to text containing a secret masked whole (the whole
    /// query item when its name holds one), then the rest of `apply`. A redirecting server re-encodes values its own
    /// way (`encodeURIComponent` keeps `!` but escapes `@`), so matching only Reqling's encodings lets a secret through.
    public func apply(to url: URL) -> String {
        let text = url.absoluteString
        guard !plainValues.isEmpty, let components = URLComponents(string: text) else {
            return apply(text)
        }
        // Assembled from slices of `text`, so no index is used after a mutation.
        var masked = ""
        var cursor = text.startIndex
        if let path = components.rangeOfPath, !path.isEmpty {
            masked += text[cursor..<path.lowerBound]
            masked += text[path].split(separator: "/", omittingEmptySubsequences: false).map { segment in
                containsSecret(Self.decoded(segment, plusIsSpace: false)) ? Substring(TemplateExpansion.mask) : segment
            }.joined(separator: "/")
            cursor = path.upperBound
        }
        if let query = components.rangeOfQuery {
            masked += text[cursor..<query.lowerBound]
            masked += text[query].split(separator: "&", omittingEmptySubsequences: false).map(maskQueryItem).joined(separator: "&")
            cursor = query.upperBound
        }
        masked += text[cursor...]
        return apply(masked)
    }

    /// Masks the value of `name=value`, or the whole item when its name holds a secret, so the key stays readable.
    private func maskQueryItem(_ item: Substring) -> Substring {
        let parts = item.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
        if containsSecret(Self.decoded(parts[0], plusIsSpace: true)) {
            return Substring(TemplateExpansion.mask)
        }
        guard parts.count == 2, containsSecret(Self.decoded(parts[1], plusIsSpace: true)) else {
            return item
        }
        return parts[0] + "=" + TemplateExpansion.mask
    }

    private func containsSecret(_ text: String) -> Bool {
        plainValues.contains { SecretText.contains(text, $0) }
    }

    private static func decoded(_ component: Substring, plusIsSpace: Bool) -> String {
        let text = plusIsSpace ? component.replacingOccurrences(of: "+", with: " ") : String(component)
        return text.removingPercentEncoding ?? text
    }

    /// `text` cut to `length` as `ScriptLimits.trimmed` cuts it, masked first if it's too long: masking what was cut
    /// would find only whole values, and leave the start of one that the cut split.
    public func trimmed(_ text: String, to length: Int) -> String {
        guard text.utf16.count > length else {
            return text
        }
        // The two differ first where the longer one masks a value that the cut splits.
        let kept = apply(Self.start(of: text, length))
        let whole = apply(Self.start(of: text, length + reach))
        let same = zip(kept.unicodeScalars, whole.unicodeScalars).prefix { $0 == $1 }.count
        let split = same < kept.unicodeScalars.count
        let masked = split ? String(kept.unicodeScalars.prefix(same)) + TemplateExpansion.mask : kept
        return ScriptLimits.trimmed(masked + "…", to: length)
    }

    private static func start(of text: String, _ length: Int) -> String {
        let end = text.utf16.index(text.startIndex, offsetBy: length, limitedBy: text.endIndex) ?? text.endIndex
        return String(text.unicodeScalars[..<end])
    }

    public func apply(_ text: String) -> String {
        guard !values.isEmpty else {
            return text
        }
        return candidates(in: text).reduce(text) { text, index in
            guard index >= values.count else {
                return SecretText.searches.reduce(text) {
                    $0.replacingOccurrences(of: values[index], with: TemplateExpansion.mask, options: $1)
                }
            }
            return base64Cores[index - values.count].mask(in: text)
        }
    }

    /// The indices into `values`, then `base64Cores`, of those that may occur in `text`, in order: every value that isn't
    /// ASCII, the ASCII ones starting somewhere in it, and the cores that are in it. In text that isn't ASCII, case
    /// folding can match an ASCII value too (the Kelvin sign is a `k`), so only searching for each settles it. Masking
    /// inserts no ASCII, so it never makes an ASCII value appear that `text` lacked.
    private func candidates(in text: String) -> [Int] {
        var found = Set(otherValues)
        var isASCII = true
        // The two units before this one, so a body is read once and never copied.
        var first: UInt16 = 0
        var second: UInt16 = 0
        var read = 0
        for unit in text.utf16 {
            if unit >= 0x80 {
                isASCII = false
                guard !base64Cores.isEmpty else {
                    break
                }
            }
            if read >= 2, let indices = asciiStarts[Self.startKey(first, second, unit)] {
                found.formUnion(indices)
            }
            if read >= 2, let indices = coreStarts[Self.key(first, second, unit)] {
                // Base64 text holds the start of nearly every core, so only whole ones count.
                let rest = text.utf16.dropFirst(read - 2)
                found.formUnion(indices.filter { rest.starts(with: base64Cores[$0].text.utf16) }.map { values.count + $0 })
            }
            (first, second) = (second, unit)
            read += 1
        }
        if !isASCII {
            found.formUnion(values.indices)
        }
        // Most values are escaped ones, and nothing outside ASCII matches the `\` or `%` they were escaped with.
        let missing = [UInt8(ascii: "\\"), UInt8(ascii: "%")].filter { !text.utf8.contains($0) }
        return found.filter { $0 >= values.count || !values[$0].utf8.contains(where: missing.contains) }.sorted()
    }

    /// Three ASCII characters as one key, lower-cased, so a value's start matches whatever its case in the text.
    private static func startKey(_ first: UInt16, _ second: UInt16, _ third: UInt16) -> UInt64 {
        func lowered(_ unit: UInt16) -> UInt64 {
            UInt64((65...90).contains(unit) ? unit + 32 : unit)
        }
        return lowered(first) << 32 | lowered(second) << 16 | lowered(third)
    }

    private static func key(_ first: UInt16, _ second: UInt16, _ third: UInt16) -> UInt64 {
        UInt64(first) << 32 | UInt64(second) << 16 | UInt64(third)
    }

    /// The host of a URL (`https://api.internal/x`) or of a bare hostname (`api.internal:8443/v1`, `localhost`), and
    /// `nil` for anything else. A bare value needs a dot, a port, or to be `localhost`, so `pw@server`, `prod/xyz`, or
    /// `admin:secret` never turn an ordinary word into a mask everywhere it appears.
    private static func host(in value: String) -> String? {
        if value.contains("://") {
            return URLComponents(string: value)?.host.flatMap { $0.isEmpty ? nil : $0 }
        }
        guard let match = value.wholeMatch(of: /([A-Za-z0-9-]+(?:\.[A-Za-z0-9-]+)*)(:[0-9]+)?(?:\/\S*)?/) else {
            return nil
        }
        let host = String(match.1)
        guard host.contains(".") || match.2 != nil || host.lowercased() == "localhost" else {
            return nil
        }
        return host
    }
}

/// The characters that base64 text holding a secret always has, when the secret starts at one of the three bytes that
/// four characters stand for.
private struct Base64Core: Sendable {
    let text: String
    /// Whether the character before, or after, also holds bits of the secret, beside bits of what it was joined with.
    let sharesStart: Bool
    let sharesEnd: Bool

    /// What a text can hold for `+` and `/`: as JSON may escape them, plain, percent-encoded, and URL-safe. A query may
    /// escape only the `+`, and a path only the `/`. The ones with `\/` come before those with a plain `/`, which would match
    /// from a leading one and leave its backslash.
    private static let alphabets = [
        ("+", "\\/"), ("%2B", "\\/"), ("%2b", "\\/"), ("+", "/"), ("%2B", "/"), ("%2b", "/"),
        ("+", "%2F"), ("+", "%2f"), ("%2B", "%2F"), ("%2b", "%2f"), ("-", "_"), ("\\u002B", "/"), ("\\u002b", "/")
    ]

    /// One for each byte `secret` can start at, in each alphabet. In Latin-1 as well as UTF-8, since `btoa` and some
    /// servers' Basic credentials use it.
    static func all(of secret: String) -> [Base64Core] {
        let utf8 = Data(secret.utf8)
        let latin1 = secret.data(using: .isoLatin1).flatMap { $0 == utf8 ? nil : $0 }
        return ([utf8] + [latin1].compactMap(\.self)).flatMap { bytes in
            (0..<3).flatMap { offset in
                let encoded = (Data(count: offset) + bytes).base64EncodedString()
                let end = offset + bytes.count
                let core = String(encoded.prefix(end * 8 / 6).dropFirst((offset * 8 + 5) / 6))
                return forms(of: core).map { Base64Core(text: $0, sharesStart: offset > 0, sharesEnd: end % 3 > 0) }
            }
        }
    }

    private static func forms(of core: String) -> [String] {
        guard core.contains(where: { $0 == "+" || $0 == "/" }) else {
            return [core]
        }
        return alphabets.reduce(into: []) { forms, alphabet in
            let form = core.replacingOccurrences(of: "+", with: alphabet.0).replacingOccurrences(of: "/", with: alphabet.1)
            if !forms.contains(form) {
                forms.append(form)
            }
        }
    }

    func mask(in text: String) -> String {
        let shared = #"(?:[A-Za-z0-9+_-]|\\?/|%2[BbFf]|\\u002[Bb])?"#
        // The padding goes too, since it tells the secret's length.
        let end = sharesEnd ? shared + #"(?:=|%3[Dd]|\\u003[Dd]){0,2}"# : ""
        let pattern = (sharesStart ? shared : "") + NSRegularExpression.escapedPattern(for: self.text) + end
        return text.replacingOccurrences(of: pattern, with: TemplateExpansion.mask, options: .regularExpression)
    }
}
