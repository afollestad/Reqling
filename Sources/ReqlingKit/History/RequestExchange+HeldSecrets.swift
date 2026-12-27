import CryptoKit
import Foundation
import Synchronization

/// Telling whether a past run can still be masked once Reqling no longer holds its secrets (`RunSecretMemory`), when one
/// may have been changed, deleted, or left in the project its request moved from.
extension RequestExchange {
    /// Digests of what came back holds of `secrets`, salted with the run's ID. Beside a response that spells them out, they
    /// give nothing away.
    func digests(ofHeld secrets: Set<String>) throws -> Set<Data>? {
        guard !secrets.isEmpty else {
            return nil
        }
        let mask = SecretMask(secrets: secrets)
        let found = try outcomeContents().reduce(into: Set<Data>()) { $0.formUnion(mask.found(in: $1)) }
        return found.isEmpty ? nil : Set(found.map(digest))
    }

    /// Whether `mask` covers every secret this run was recorded to hold.
    func isCovered(by mask: SecretMask) -> Bool {
        secretDigests.map { $0.isSubset(of: mask.names.map(digest)) } ?? true
    }

    private func digest(_ name: Data) -> Data {
        Data(SHA256.hash(data: Data(id.description.utf8) + name))
    }

    /// Every body and binary message of the outcome as it is, then all of its text.
    private func outcomeContents() throws -> [Data] {
        let bytes = Mutex<[Data]>([])
        let encoder = JSONEncoder()
        encoder.dataEncodingStrategy = .custom { data, encoder in
            bytes.withLock { $0.append(data) }
            var container = encoder.singleValueContainer()
            try container.encodeNil()
        }
        let text = Self.strings(in: try JSONSerialization.jsonObject(with: try encoder.encode(outcome))).joined(separator: "\n")
        let messages = (webSocket?.entries ?? []).compactMap { entry -> Data? in
            guard case .message(let message) = entry.kind, message.isBase64 else {
                return nil
            }
            return Data(base64Encoded: message.text)
        }
        return bytes.withLock { $0 } + messages + [Data(text.utf8)]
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
