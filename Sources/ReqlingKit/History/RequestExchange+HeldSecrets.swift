import CryptoKit
import Foundation
import Synchronization

/// Telling whether a past run can still be masked once Reqling no longer holds its secrets (`RunSecretMemory`), when one
/// may have been changed, deleted, or left in the project its request moved from.
extension RequestExchange {
    /// Digests of those of `secrets` this run holds, salted with its ID. Beside a run that spells them out, they give
    /// nothing away.
    func digests(ofHeld secrets: Set<String>) throws -> Set<Data>? {
        guard !secrets.isEmpty else {
            return nil
        }
        let mask = SecretMask(secrets: secrets)
        let found = try contents().reduce(into: Set<Data>()) { $0.formUnion(mask.found(in: $1.bytes, areCut: $1.areCut)) }
        return found.isEmpty ? nil : Set(found.map(digest))
    }

    /// Whether `mask` covers every secret this run was recorded to hold.
    func isCovered(by mask: SecretMask) -> Bool {
        secretDigests.map { $0.isSubset(of: mask.names.map(digest)) } ?? true
    }

    private func digest(_ name: Data) -> Data {
        Data(SHA256.hash(data: Data(id.description.utf8) + name))
    }

    /// Every body and binary message that came back as it is, then all the text sent and received, and the template's, with
    /// each text that may have been cut again on its own.
    private func contents() throws -> [(bytes: Data, areCut: Bool)] {
        let bytes = Mutex<[Data]>([])
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { data, encoder in
            bytes.withLock { $0.append(data) }
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
        let encoded = try encoder.encode(Contents(spec: spec, request: request, outcome: outcome))
        let texts = Self.strings(in: try JSONSerialization.jsonObject(with: encoded))
        let messages = (webSocket?.entries ?? []).compactMap { entry -> (bytes: Data, areCut: Bool)? in
            guard case .message(let message) = entry.kind, message.isBase64 else {
                return nil
            }
            return Data(base64Encoded: message.text).map { (bytes: $0, areCut: SecretMask.mayBeCut(message.text)) }
        }
        let cut = texts.filter(SecretMask.mayBeCut).map { (bytes: Data($0.utf8), areCut: true) }
        let whole = bytes.withLock { $0 } + [Data(texts.joined(separator: "\n").utf8)]
        return whole.map { (bytes: $0, areCut: false) } + messages + cut
    }

    private struct Contents: Encodable {
        let spec: RequestKind?
        let request: ResolvedHTTPRequest?
        let outcome: Outcome
    }

    private static func strings(in value: Any) -> [String] {
        switch value {
        case let text as String: [text]
        case let list as [Any]: list.flatMap(strings)
        case let object as [String: Any]: object.values.flatMap(strings)
        default: []
        }
    }
}
