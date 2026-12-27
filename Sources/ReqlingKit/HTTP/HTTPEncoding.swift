import Foundation
import ReqlingScriptProtocol
import UniformTypeIdentifiers

/// How a request writes the text it is given.
enum HTTPEncoding {
    /// `name=value` items joined with `&`; an empty value sends the bare name (`?flag`).
    static func query(_ items: [(String, String)]) -> String {
        items.map { key, value in
            let name = URLEncoding.queryComponent(key)
            return value.isEmpty ? name : "\(name)=\(URLEncoding.queryComponent(value))"
        }
        .joined(separator: "&")
    }

    /// `request` as URLSession must be given it. It sends each character of a header's value as one byte, and ends the
    /// value at the first character past Latin-1, so a value holding one goes as UTF-8.
    static func sendable(_ request: URLRequest) -> URLRequest {
        var sendable = request
        for (name, value) in request.allHTTPHeaderFields ?? [:] where value.unicodeScalars.contains(where: { $0.value > 0xFF }) {
            sendable.setValue(utf8Header(value), forHTTPHeaderField: name)
        }
        return sendable
    }

    /// `value` with each byte of its UTF-8 as the Latin-1 character URLSession sends as that byte.
    static func utf8Header(_ value: String) -> String {
        String(String.UnicodeScalarView(value.utf8.map { Unicode.Scalar($0) }))
    }

    /// Whether `text` is a token (RFC 9110 §5.6.2), as a method's and a header's names must be.
    static func isToken(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { isAlphanumeric($0) || tokenSymbols.contains($0) }
    }

    private static let tokenSymbols = Set("!#$%&'*+-.^_`|~".utf8)

    /// The MIME type for a file name's extension, or `application/octet-stream`.
    static func mimeType(forFileName name: String) -> String {
        let fileExtension = (name as NSString).pathExtension
        return UTType(filenameExtension: fileExtension)?.preferredMIMEType ?? "application/octet-stream"
    }

    private static func isAlphanumeric(_ byte: UInt8) -> Bool {
        (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(byte)
            || (UInt8(ascii: "A")...UInt8(ascii: "Z")).contains(byte)
            || (UInt8(ascii: "0")...UInt8(ascii: "9")).contains(byte)
    }
}

/// A header Reqling adds on its own. Overridable ones can be turned off or replaced by a user header of the same
/// name; the others are set by the URL loading system and shown for information only.
public struct AutoHeader: Hashable, Sendable {
    public let name: String
    public let value: String
    public let isOverridable: Bool
    /// What macOS sends in this header's place once it is turned off, such as "*/*"; `nil` when nothing is sent.
    public let systemFallback: String?
    /// Whether it is sent until turned off; one that is off by default (a WebSocket's `Origin`) is sent once turned on.
    public let isOnByDefault: Bool

    public init(name: String, value: String, isOverridable: Bool, systemFallback: String? = nil, isOnByDefault: Bool = true) {
        self.name = name
        self.value = value
        self.isOverridable = isOverridable
        self.systemFallback = systemFallback
        self.isOnByDefault = isOnByDefault
    }

    public var key: String {
        name.lowercased()
    }
}

/// Encodes `multipart/form-data` bodies.
struct MultipartEncoder {
    struct Part {
        var name: String
        var fileName: String?
        var contentType: String?
        var data: Data
    }

    let boundary: String

    var contentType: String {
        "multipart/form-data; boundary=\(boundary)"
    }

    func encode(_ parts: [Part]) -> Data {
        var body = Data()
        for part in parts {
            body.append("--\(boundary)\r\n")
            var disposition = "Content-Disposition: form-data; name=\"\(Self.quoted(part.name))\""
            if let fileName = part.fileName {
                disposition += "; filename=\"\(Self.quoted(fileName))\""
            }
            body.append("\(disposition)\r\n")
            if let contentType = part.contentType {
                body.append("Content-Type: \(contentType)\r\n")
            }
            body.append("\r\n")
            body.append(part.data)
            body.append("\r\n")
        }
        body.append("--\(boundary)--\r\n")
        return body
    }

    /// Escapes the characters a quoted `Content-Disposition` parameter cannot hold, as browsers do.
    private static func quoted(_ text: String) -> String {
        text.replacingOccurrences(of: "\"", with: "%22")
            .replacingOccurrences(of: "\r", with: "%0D")
            .replacingOccurrences(of: "\n", with: "%0A")
    }
}

extension Data {
    mutating func append(_ string: String) {
        append(Data(string.utf8))
    }
}
