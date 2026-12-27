import Foundation
import ReqlingScriptProtocol

/// Masks secrets in the text agents read. Bytes can't be masked, so it finds secrets in those instead.
struct SecretMask: Sendable {
    private let secrets: Set<String>
    private let redaction: SecretRedaction
    /// What `finds` looks for besides masked text, worked out once, since it can run for every message of a stream: the bytes
    /// a base64 secret stands for, and what isn't ASCII in each encoding.
    private let bytesScan: SecretScan
    /// What `found(in:)` calls each secret in `bytesScan`.
    private let bytesNames: [Data]

    init(secrets: Set<String>) {
        self.secrets = secrets
        redaction = SecretRedaction(secrets: secrets, coveringBase64: true)
        let decodedKeys = Set(redaction.plainValues.compactMap(Self.decoded)).map { ($0, $0) }
        let encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian, .windowsCP1252]
        let others = redaction.values.filter { !$0.utf8.allSatisfy { $0 < 0x80 } }.flatMap { value in
            encodings.compactMap { encoding in value.data(using: encoding).map { (Data(value.utf8), $0) } }
        }
        bytesNames = (decodedKeys + others).map(\.0)
        bytesScan = SecretScan((decodedKeys + others).map { Array($1) })
    }

    /// `text` masked, with what may be the start of a secret at its end when it may have been cut there (`mayBeCut`): that
    /// matches no secret whole.
    func callAsFunction(_ text: String) -> String {
        let masked = redaction.apply(text)
        var left = Self.mayBeCut(text) ? redaction.split(atEndOf: text).length : 0
        guard left > 0 else {
            return masked
        }
        // Masking leaves no more of the split end than it had, so dropping that many units it left drops all of it.
        var kept = masked.unicodeScalars[...]
        while let last = kept.last, left > 0 || TemplateResolver.mask.unicodeScalars.contains(last) {
            kept.removeLast()
            left -= TemplateResolver.mask.unicodeScalars.contains(last) ? 0 : UTF16.width(last)
        }
        return String(kept) + TemplateResolver.mask
    }

    /// Whether `text` is as long as the run history, or a request's preview, leaves a longer one: up to three bytes short of
    /// the limit, so as not to split a character.
    static func mayBeCut(_ text: String) -> Bool {
        [RunHistoryStore.messageLimit, ResolvedHTTPRequest.bodyPreviewLimit].contains { ($0 - 3...$0).contains(text.utf8.count) }
    }

    func callAsFunction(_ rows: [KeyValuePair]) -> [KeyValuePair] {
        rows.map { row in
            var row = row
            row.value = self(row.value)
            return row
        }
    }

    /// A request is recorded with only the secrets its run saw masked, and only as they are.
    func callAsFunction(_ request: ResolvedHTTPRequest) -> ResolvedHTTPRequest {
        var request = request
        request.url = self(request.url)
        request.headers = self(request.headers)
        request.bodyPreview = request.bodyPreview.map { self($0) }
        return request
    }

    /// This mask with `more` masked in the same pass. In two, a secret inside a longer one could be masked first, and leave
    /// the rest of that one showing.
    func adding(_ more: Set<String>) -> SecretMask {
        more.isSubset(of: secrets) ? self : SecretMask(secrets: secrets.union(more))
    }

    /// Whether `bytes` seem to hold a secret, in UTF-8, UTF-16, or Windows' Latin encoding, or the start of one at their end
    /// when they were cut there.
    func finds(in bytes: Data, areCut: Bool = false) -> Bool {
        !found(in: bytes, areCut: areCut).isEmpty
    }

    /// Everything `found(in:)` can name.
    var names: Set<Data> {
        Set(bytesNames + redaction.texts.map { Data($0.utf8) })
    }

    /// The secrets that `bytes` seem to hold, or to end with the start of when they were cut, each named by the text or
    /// bytes it's found as.
    func found(in bytes: Data, areCut: Bool = false) -> Set<Data> {
        // UTF-16 puts zeros beside ASCII. Everything else becomes a space, since a redaction searches ASCII in one pass,
        // and any other text once for every secret.
        let ascii = Data(bytes.lazy.filter { $0 != 0 }.map { $0 < 0x80 ? $0 : 0x20 })
        // swiftlint:disable:next optional_data_string_conversion
        let text = String(decoding: ascii, as: UTF8.self)
        var (texts, raw) = (redaction.found(inASCII: text), bytesScan.found(in: Array(bytes)))
        if areCut {
            texts += redaction.split(atEndOf: text).texts
            raw.formUnion(bytesScan.starts(atEndOf: Array(bytes)).keys)
        }
        return Set(texts.map { Data($0.utf8) } + raw.map { bytesNames[$0] })
    }

    /// The bytes of a secret stored as base64, URL-safe or not, as keys often are: shown as base64, they spell it out.
    /// `nil` when there are so few that they'd turn up by chance.
    private static func decoded(_ secret: String) -> Data? {
        let standard = secret.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        return Data(base64Encoded: standard + padding).flatMap { $0.count >= 6 ? $0 : nil }
    }
}
