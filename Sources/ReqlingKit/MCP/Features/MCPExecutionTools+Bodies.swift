import Foundation
import MCP

/// Response bodies through the execution tools. A cut can split a secret, and its start alone matches none, so each body
/// is masked, or searched, as far as `cutMargin` past where it's cut.
extension MCPExecutionTools {
    /// Longer than any secret expected, however it's encoded.
    static let cutMargin = 64 * 1_024

    /// `body` as masked text, or as base64 when it isn't text, cut to `bodyLimit`, and whether it was cut. One whose
    /// bytes hold a secret is left out, since those can't be masked.
    static func describe(body: Data, mask: SecretMask) -> (entries: [String: Value], isCut: Bool) {
        if let text = String(data: body, encoding: .utf8) {
            let masked = masked(text, mask: mask)
            // Zeros can be UTF-16, which reads as UTF-8 while it's all ASCII, with none of its secrets matched.
            guard !masked.utf8.contains(0) || !mask.finds(in: Data(masked.utf8)) else {
                return withheldBody
            }
            return (["body": .string(masked.prefix(utf8Count: bodyLimit))], masked.utf8.count > bodyLimit)
        }
        let cut = body.prefix(bodyLimit * 3 / 4)
        guard !mask.finds(in: body.prefix(cut.count + cutMargin)) else {
            return withheldBody
        }
        return (["bodyBase64": .string(cut.base64EncodedString())], cut.count < body.count)
    }

    private static var withheldBody: (entries: [String: Value], isCut: Bool) {
        (["bodyWithheld": "The body isn't UTF-8 text and seems to hold a secret value, which can't be masked, so it's left out."], false)
    }

    /// `text` masked, whole or at least as far as `cutMargin` past `bodyLimit`.
    private static func masked(_ text: String, mask: SecretMask) -> String {
        let byteCount = text.utf8.count
        var length = bodyLimit + 2 * cutMargin
        // Masking can shorten a text, so it can take more of it to fill the limit.
        while length < byteCount {
            let masked = mask(text.prefix(utf8Count: length))
            if masked.utf8.count >= bodyLimit + cutMargin {
                return masked
            }
            length *= 2
        }
        return mask(text)
    }
}
