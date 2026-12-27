import Foundation
import ReqlingTemplating

/// Masks a run's secret values in text that no masked resolution produced: URLSession and Security error messages,
/// and the final URL after redirects. It covers each secret as stored and as resolved, as JSON holds it, in the encodings
/// a URL gives it, and, for one that reads as a URL or a bare hostname, its host (a TLS error quotes just the host).
///
/// Matching ignores case, since URLs come back with their hosts lower-cased. Values shorter than
/// `VariableLayers.minimumSecretLength` are left alone, as the scripts' leak guard leaves them.
public struct SecretRedaction: Sendable {
    /// The secrets as stored, as resolved, and as JSON holds both, for matching decoded URL components.
    public private(set) var plainValues: Set<String> = []
    private var secrets: Set<String> = []
    private let coversBase64: Bool
    /// Longest first, so a secret inside another is masked whole.
    private var forms: [Form] = []
    private var knownForms: Set<String> = []
    /// Indexed after `forms`; empty unless asked for.
    private var base64Cores: [Base64Core] = []
    /// Finds the ASCII ones among `forms` in text lower-cased.
    private var asciiScan = SecretScan([])
    /// Finds `base64Cores`, whose case counts.
    private var coreScan = SecretScan([])
    /// The forms that aren't ASCII, which case folding can match in ways no ASCII scan sees: searched for in every text.
    private var otherForms: [Int] = []
    /// More UTF-16 units than any form takes in a text, where one can be spelled with more than it has here.
    private var reach = 16

    /// Masks `secrets` as given, with their encodings and hosts. `coveringBase64` masks them inside base64 text too, as a
    /// server echoes a Basic `Authorization` header, whatever they were joined with.
    public init(secrets: some Sequence<String>, coveringBase64: Bool = false) {
        coversBase64 = coveringBase64
        insert(secrets)
    }

    /// Masks `secrets` too, keeping what was worked out for the ones before: that takes up to milliseconds for each, and a
    /// stream script can make one on every message.
    public mutating func insert(_ secrets: some Sequence<String>) {
        let added = Set(secrets).subtracting(self.secrets)
        guard !added.isEmpty else {
            return
        }
        self.secrets.formUnion(added)
        let plain = Set(added.flatMap(SecretText.forms)).subtracting(plainValues)
        plainValues.formUnion(plain)
        var values = plain
        for value in Set(added.flatMap(SecretText.plainForms)) where value.utf8.count <= Self.encodedLimit {
            values.formUnion(RequestURLText.escapings(of: value))
            values.insert(URLEncoding.queryComponent(value))
            values.insert(URLEncoding.formComponent(value))
            values.formUnion([.urlPathAllowed, Self.keptByJavaScript, Self.unreserved].compactMap(value.addingPercentEncoding))
            if let host = Self.host(in: value) {
                values.insert(host)
            }
        }
        let new = values.subtracting(knownForms).map(Form.init).filter { $0.length >= VariableLayers.minimumSecretLength }
        knownForms.formUnion(new.map(\.text))
        forms = (forms + new).sorted { $0.length > $1.length }
        asciiScan = SecretScan(forms.map(\.lowered))
        otherForms = forms.indices.filter { forms[$0].lowered.isEmpty }
        let cores = coversBase64 ? plain.filter { $0.utf8.count <= Self.encodedLimit }.flatMap(Base64Core.all(of:)) : []
        if !cores.isEmpty {
            base64Cores = (base64Cores + cores).sorted { $0.secretLength > $1.secretLength }
            coreScan = SecretScan(base64Cores.map { Array($0.text.utf8) })
        }
        reach = max(reach, 4 * ((new.map(\.text) + cores.map(\.text)).map(\.utf16.count).max() ?? 0) + 16)
    }

    /// Every text masked for the secrets, but for base64.
    public var values: [String] {
        forms.map(\.text)
    }

    /// The longest secret, in bytes, looked for in URL encodings and base64 too. Writing all of those out takes seconds for
    /// a megabyte, as a script can save a response body, and the longest keys take a few thousand.
    public static let encodedLimit = 16 * 1_024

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

    /// Every text it masks.
    public var texts: [String] {
        values + base64Cores.map(\.text)
    }

    /// Those of `texts` that `text` holds, which must be ASCII.
    public func found(inASCII text: String) -> [String] {
        let others = Set(otherForms)
        return candidates(in: text).filter { !others.contains($0) }.map(text(at:))
    }

    /// Those of `texts` that `text` may end with the start of, having been cut there, and how many UTF-16 units of it the
    /// longest start takes. One of a character or two doesn't count: nearly any text ends with the start of something.
    public func split(atEndOf text: String) -> (texts: [String], length: Int) {
        let end = String(decoding: Array(text.utf16.suffix(reach)), as: UTF16.self)
        let folded = Array(Self.folded(end).utf8)
        var starts = asciiScan.starts(atEndOf: folded)
        for (index, count) in SecretScan(otherForms.map { Array(Self.folded(forms[$0].text).utf8) }).starts(atEndOf: folded) {
            starts[otherForms[index]] = count
        }
        var lengths = starts.mapValues { count in
            // swiftlint:disable:next optional_data_string_conversion
            String(decoding: folded.suffix(count), as: UTF8.self).utf16.count
        }
        for (index, count) in coreScan.starts(atEndOf: Array(end.utf8)) {
            lengths[forms.count + index] = count
        }
        lengths = lengths.filter { $0.value >= 3 }
        return (lengths.keys.map(text(at:)), lengths.values.max() ?? 0)
    }

    /// The text at `index` into `forms`, then `base64Cores`.
    private func text(at index: Int) -> String {
        index < forms.count ? forms[index].text : base64Cores[index - forms.count].text
    }

    /// `text` as `searches` compares it: whatever its case, and however its accented letters are spelled.
    private static func folded(_ text: String) -> String {
        text.folding(options: .caseInsensitive, locale: nil).decomposedStringWithCanonicalMapping
    }

    public func apply(_ text: String) -> String {
        guard !forms.isEmpty else {
            return text
        }
        return candidates(in: text).reduce(text) { text, index in
            guard index >= forms.count else {
                return SecretText.replacing(forms[index].text, in: text, with: TemplateExpansion.mask)
            }
            return base64Cores[index - forms.count].mask(in: text)
        }
    }

    /// The indices into `forms`, then `base64Cores`, of those that may occur in `text`, in order: every value that isn't
    /// ASCII, and the ASCII ones and the cores that are in it. In text that isn't ASCII, case folding can match an ASCII
    /// value too (the Kelvin sign is a `k`), so only searching for each settles it. Masking inserts no ASCII, so it never
    /// makes an ASCII value appear that `text` lacked.
    private func candidates(in text: String) -> [Int] {
        var found = Set(forms.indices)
        if text.utf8.allSatisfy({ $0 < 0x80 }) {
            found = asciiScan.found(in: text.utf8.map(Self.lowered)).union(otherForms)
        }
        found.formUnion(coreScan.found(in: Array(text.utf8)).map { forms.count + $0 })
        // Most values are escaped ones, and nothing outside ASCII matches the `\` or `%` they were escaped with.
        let missing = [UInt8(ascii: "\\"), UInt8(ascii: "%")].filter { !text.utf8.contains($0) }
        return found.filter { $0 >= forms.count || !forms[$0].text.utf8.contains(where: missing.contains) }.sorted()
    }

    fileprivate static func lowered(_ byte: UInt8) -> UInt8 {
        (65...90).contains(byte) ? byte + 32 : byte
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

/// One way a text can hold a secret.
private struct Form: Sendable {
    let text: String
    /// Kept, since counting characters takes a while, as finding what to scan for does.
    let length: Int
    /// Its bytes lower-cased; empty when it isn't ASCII.
    let lowered: [UInt8]

    init(_ text: String) {
        self.text = text
        length = text.count
        lowered = text.utf8.allSatisfy { $0 < 0x80 } ? text.utf8.map(SecretRedaction.lowered) : []
    }
}

/// The characters that base64 text holding a secret always has, when the secret starts at one of the three bytes that
/// four characters stand for.
private struct Base64Core: Sendable {
    let text: String
    let secretLength: Int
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
        let length = secret.count
        return ([utf8] + [latin1].compactMap(\.self)).flatMap { bytes in
            (0..<3).flatMap { offset in
                let encoded = (Data(count: offset) + bytes).base64EncodedString()
                let end = offset + bytes.count
                let core = String(encoded.prefix(end * 8 / 6).dropFirst((offset * 8 + 5) / 6))
                return forms(of: core).map { Base64Core(text: $0, secretLength: length, sharesStart: offset > 0, sharesEnd: end % 3 > 0) }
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
