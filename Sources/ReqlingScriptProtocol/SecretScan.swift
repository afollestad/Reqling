/// Finds which of many secrets a text holds in one pass, since a stream script can make a new one on every event. The time
/// it takes doesn't grow with their length: a server that picks both a token and a body can make one nearly match at every
/// place in the other.
public struct SecretScan: Sendable {
    /// Bytes a secret needs to be found.
    private static let shortest = 3

    private let secrets: [[UInt8]]
    /// The indices of the secrets by their first three bytes.
    private let starts: [UInt32: [Int]]

    public init(_ secrets: [[UInt8]]) {
        self.secrets = secrets
        starts = Dictionary(grouping: secrets.indices.filter { secrets[$0].count >= Self.shortest }) { index in
            Self.key(secrets[index][0], secrets[index][1], secrets[index][2])
        }
    }

    /// The indices of the secrets that `text` holds. An array, since a generic parameter is slow in another module.
    public func found(in text: [UInt8]) -> Set<Int> {
        guard !starts.isEmpty else {
            return []
        }
        var found: Set<Int> = []
        // How each secret stands, made at the first start of one, as most texts have none.
        var matches: [Match] = []
        var active: [Int] = []
        var (first, second): (UInt8, UInt8) = (0, 0)
        for (offset, byte) in text.enumerated() {
            if !active.isEmpty {
                active.removeAll { index in
                    matches[index].take(byte, of: secrets[index])
                    guard matches[index].length < secrets[index].count else {
                        found.insert(index)
                        return true
                    }
                    return matches[index].length < Self.shortest
                }
            }
            if offset >= 2, let indices = starts[Self.key(first, second, byte)] {
                if matches.isEmpty {
                    matches = Array(repeating: Match(), count: secrets.count)
                }
                for index in indices where matches[index].length < Self.shortest {
                    matches[index].length = Self.shortest
                    if secrets[index].count == Self.shortest {
                        found.insert(index)
                    } else {
                        active.append(index)
                    }
                }
            }
            (first, second) = (second, byte)
        }
        return found
    }

    /// How many bytes of each secret's start `text` ends with, for those of which it has at least three, but not all.
    public func starts(atEndOf text: [UInt8]) -> [Int: Int] {
        var lengths: [Int: Int] = [:]
        for (index, secret) in secrets.enumerated() where secret.count > Self.shortest {
            var match = Match()
            for byte in text.suffix(secret.count - 1) {
                match.take(byte, of: secret)
            }
            if match.length >= Self.shortest {
                lengths[index] = match.length
            }
        }
        return lengths
    }

    private static func key(_ first: UInt8, _ second: UInt8, _ third: UInt8) -> UInt32 {
        UInt32(first) << 16 | UInt32(second) << 8 | UInt32(third)
    }
}

/// How much of a secret's start a text ends with so far, kept as Knuth, Morris and Pratt do: when the next byte doesn't fit,
/// it falls back to a shorter start the text also ends with, so none of the text is read again.
private struct Match {
    var length = 0
    /// For each length of the secret's start reached so far, that of the longest shorter start it ends with.
    private var fallbacks: [Int] = []

    mutating func take(_ byte: UInt8, of secret: [UInt8]) {
        while length > 0, secret[length] != byte {
            length = fallback(from: length, of: secret)
        }
        if secret[length] == byte {
            length += 1
        }
    }

    private mutating func fallback(from length: Int, of secret: [UInt8]) -> Int {
        while fallbacks.count < length {
            let byte = secret[fallbacks.count]
            var shorter = fallbacks.last ?? 0
            while shorter > 0, secret[shorter] != byte {
                shorter = fallbacks[shorter - 1]
            }
            fallbacks.append(!fallbacks.isEmpty && secret[shorter] == byte ? shorter + 1 : 0)
        }
        return fallbacks[length - 1]
    }
}
