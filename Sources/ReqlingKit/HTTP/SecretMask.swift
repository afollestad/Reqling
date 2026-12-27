import Foundation
import ReqlingScriptProtocol

/// Masks secrets in the text agents read, one redaction after another. Bytes can't be masked, so it finds secrets in
/// those instead.
struct SecretMask: Sendable {
    private let redactions: [SecretRedaction]
    /// What `finds` looks for besides masked text, worked out once, since it can run for every message of a stream.
    private let decodedKeys: Set<Data>
    private let otherValues: Set<String>

    init(_ redactions: [SecretRedaction]) {
        self.redactions = redactions
        decodedKeys = Set(redactions.flatMap(\.plainValues).compactMap(Self.decoded))
        otherValues = Set(redactions.flatMap(\.values).filter { !$0.utf8.allSatisfy { $0 < 0x80 } })
    }

    func callAsFunction(_ text: String) -> String {
        redactions.reduce(text) { $1.apply($0) }
    }

    /// This mask with `redaction` applied first.
    func following(_ redaction: SecretRedaction) -> SecretMask {
        SecretMask([redaction] + redactions)
    }

    /// Whether `bytes` seem to hold a secret, in UTF-8, UTF-16, or Windows' Latin encoding.
    func finds(in bytes: Data) -> Bool {
        // UTF-16 puts zeros beside ASCII. Everything else becomes a space, since a redaction searches ASCII in one pass,
        // and any other text once for every secret.
        let ascii = Data(bytes.lazy.filter { $0 != 0 }.map { $0 < 0x80 ? $0 : 0x20 })
        // swiftlint:disable:next optional_data_string_conversion
        let text = String(decoding: ascii, as: UTF8.self)
        if redactions.contains(where: { $0.apply(text) != text }) {
            return true
        }
        if decodedKeys.contains(where: { bytes.range(of: $0) != nil }) {
            return true
        }
        let encodings: [String.Encoding] = [.utf8, .utf16LittleEndian, .utf16BigEndian, .windowsCP1252]
        return otherValues.contains { secret in
            encodings.contains { encoding in
                secret.data(using: encoding).map { bytes.range(of: $0) != nil } ?? false
            }
        }
    }

    /// The bytes of a secret stored as base64, URL-safe or not, as keys often are: shown as base64, they spell it out.
    /// `nil` when there are so few that they'd turn up by chance.
    private static func decoded(_ secret: String) -> Data? {
        let standard = secret.replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
        let padding = String(repeating: "=", count: (4 - standard.utf8.count % 4) % 4)
        return Data(base64Encoded: standard + padding).flatMap { $0.count >= 6 ? $0 : nil }
    }
}
