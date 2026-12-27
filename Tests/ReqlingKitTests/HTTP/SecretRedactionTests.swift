import Foundation
import ReqlingScriptProtocol
import XCTest

@testable import ReqlingKit
import ReqlingTemplating

final class SecretRedactionTests: XCTestCase {
    private func redaction(_ secrets: [String: String]) -> SecretRedaction {
        let entries = secrets.mapValues { VariableScope.Entry(value: $0, source: .override, isSecret: true) }
        return SecretRedaction(resolver: TemplateResolver(scope: VariableScope(entries: entries)))
    }

    /// A header's value goes out without them, so a server echoes it so too.
    func testASecretIsMaskedWithoutTheSpaceAndLineBreaksAroundIt() {
        let redaction = SecretRedaction(secrets: [" s3cret-token\n"], coveringBase64: true)

        XCTAssertEqual(redaction.apply("Bearer s3cret-token"), "Bearer \(TemplateResolver.mask)")
        XCTAssertEqual(redaction.apply(Data("s3cret-token".utf8).base64EncodedString()), TemplateResolver.mask)
        XCTAssertEqual(redaction.apply("[ s3cret-token\n]"), "[\(TemplateResolver.mask)]")
    }

    /// A redirecting server re-encodes a value its own way; `encodeURIComponent` keeps `!` but escapes `@`.
    func testAFinalURLMasksSecretsHowEverTheServerEncodedThem() throws {
        let redaction = redaction(["key": "p@ss!word"])
        let url = try XCTUnwrap(URL(string: "https://api.example.com/v1/p%40ss!word/items?key=p%40ss!word&page=2&q=a+b"))

        let masked = redaction.apply(to: url)

        XCTAssertFalse(masked.contains("ss!word"))
        XCTAssertFalse(masked.removingPercentEncoding?.contains("p@ss!word") ?? true)
        XCTAssertTrue(masked.hasPrefix("https://api.example.com/v1/"))
        XCTAssertTrue(masked.hasSuffix("?key=\(TemplateResolver.mask)&page=2&q=a+b"))
    }

    func testASecretEscapedWholeIsMasked() {
        let redaction = SecretRedaction(secrets: ["a/b c&d!"])

        XCTAssertEqual(redaction.apply("next=a%2Fb%20c%26d!&x"), "next=\(TemplateResolver.mask)&x", "encodeURIComponent")
        XCTAssertEqual(redaction.apply("next=a%2fb%20c%26d%21&x"), "next=\(TemplateResolver.mask)&x", "RFC 3986")
    }

    func testTheStartOfASecretIsFoundWhereATextWasCut() {
        let redaction = SecretRedaction(secrets: ["t0ken-secret", "k\"ey\"\nvalue", "p@ss word", "ünïcode-key"], coveringBase64: true)
        let basic = Data("ann:t0ken-secret".utf8).base64EncodedString()
        let ends = [
            "t0ken-secre", "T0K", #"k\"ey\"\nval"#, #"k\u0022ey"#, "p%40ss%20w", "ünïc", "u\u{308}NI\u{308}CODE",
            String(basic.dropFirst(6).prefix(8))
        ]

        for end in ends {
            XCTAssertEqual(redaction.split(atEndOf: "x " + end).length, end.decomposedStringWithCanonicalMapping.utf16.count, end)
        }
        for end in ["t0ken-secret", "t0", "secret", "t0ken-x", "ü", "", String(basic.dropFirst(6).prefix(8)).lowercased()] {
            XCTAssertEqual(redaction.split(atEndOf: "x " + end).length, 0, end)
        }
    }

    /// Masking scans for where a value may start rather than searching once per value; it must mask exactly what that
    /// search would, whatever the case, overlap, encoding, or characters.
    func testMaskingMatchesSearchingForEveryValue() {
        let secrets = [
            "a": "Tok3n-Value", "b": "tok3n", "c": "p@ss word", "d": "ünïcode-key", "e": "kelvin-key", "f": "api.internal:8443",
            "g": "xyz", "h": "•••mask", "i": "\u{212A}ey-42"
        ]
        let redaction = redaction(secrets)
        let coveringBase64 = SecretRedaction(secrets: Array(secrets.values), coveringBase64: true)
        let texts = [
            "Bearer TOK3N-VALUE and tok3n-value", "a short tok3n", "p%40ss%20word and p@ss+word", "ÜNÏCODE-KEY sent",
            "a key-42", "\u{212A}elvin-key folds with no k typed", "dial API.INTERNAL:8443 then", "xy", "XYZ xyz Xy", "•••MASK", "nothing here",
            "tok3n-Value tok3n-valuE", "xyz\u{301} tok3n-value\u{301}", #"\u00FCn\u00efcode-key é p%40ss"#, ""
        ]

        for text in texts {
            let searched = redaction.values.reduce(text) { text, value in
                SecretText.searches.reduce(text) { $0.replacingOccurrences(of: value, with: TemplateResolver.mask, options: $1) }
            }
            XCTAssertEqual(redaction.apply(text), searched, text)
            XCTAssertEqual(coveringBase64.apply(text), searched, text)
        }
        XCTAssertEqual(redaction.apply("Bearer TOK3N-VALUE"), "Bearer \(TemplateResolver.mask)")
    }

    func testASecretInsideAJSONStringIsMasked() throws {
        let secret = "--KEY--\n\"a\\b\"\t<c>&'d'+/e==\u{E9}\u{1F511}\u{1}\n"
        let redaction = SecretRedaction(secrets: [secret], coveringBase64: true)
        let written = [
            "JavaScript": #"--KEY--\n\"a\\b\"\t<c>&'d'+/e==é🔑\u0001\n"#,
            "PHP": #"--KEY--\n\"a\\b\"\t<c>&'d'+\/e==\u00e9\ud83d\udd11\u0001\n"#,
            "Python": #"--KEY--\n\"a\\b\"\t<c>&'d'+/e==\u00e9\ud83d\udd11\u0001\n"#,
            "Go": #"--KEY--\n\"a\\b\"\t\u003cc\u003e\u0026'd'+/e==é🔑\u0001\n"#,
            "Gson": #"--KEY--\n\"a\\b\"\t\u003cc\u003e\u0026\u0027d\u0027+/e\u003d\u003dé🔑\u0001\n"#,
            ".NET": #"--KEY--\n\u0022a\\b\u0022\t\u003Cc\u003E\u0026\u0027d\u0027\u002B/e==\u00E9\uD83D\uDD11\u0001\n"#
        ]

        for (writer, text) in written {
            let decoded = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(#"["\#(text)"]"#.utf8)) as? [String])
            XCTAssertEqual(decoded, [secret], writer)
            XCTAssertEqual(redaction.apply(#"{"key":"\#(text)"}"#), #"{"key":"\#(TemplateResolver.mask)"}"#, writer)
            let trimmed = String(text.dropLast(2))
            XCTAssertEqual(redaction.apply(#"{"key":"\#(trimmed)"}"#), #"{"key":"\#(TemplateResolver.mask)"}"#, writer)
        }
        for options in [JSONSerialization.WritingOptions(), .withoutEscapingSlashes] {
            let data = try JSONSerialization.data(withJSONObject: ["key": secret], options: options)
            XCTAssertEqual(redaction.apply(String(bytes: data, encoding: .utf8) ?? ""), #"{"key":"\#(TemplateResolver.mask)"}"#)
        }
    }

    func testSecretsAddedOneByOneAreMaskedAsTheyAreTogether() throws {
        let secrets = [
            "t0ken", "Bearer t0ken-long", "my-l0ng-token", "Bearer my-l0ng-token; admin", "p@ss word", "p%40ss%20word",
            "ünïcode-key", "https://api.internal/x", "a/b\"c\nd", "Bearer t0ken", "t0ken", "xy"
        ]
        let texts = secrets.flatMap { secret in
            ["<\(secret)>", "<\(secret.uppercased())>", Data("ann:\(secret)".utf8).base64EncodedString(), "cut \(secret.dropLast(2))"]
        } + ["dial api.internal", "p%40ss%20word", #"a\/b\"c\nd"#, "p%40ss+word and T0KEN", "nothing"]
        let url = try XCTUnwrap(URL(string: "https://api.test/p%40ss%20word?q=t0ken"))
        for coveringBase64 in [false, true] {
            let together = SecretRedaction(secrets: secrets, coveringBase64: coveringBase64)
            var added = SecretRedaction(secrets: [], coveringBase64: coveringBase64)
            for secret in secrets {
                added.insert([secret])
            }

            XCTAssertEqual(added.plainValues, together.plainValues)
            XCTAssertEqual(Set(added.texts), Set(together.texts))
            XCTAssertEqual(added.texts.count, together.texts.count)
            XCTAssertEqual(added.apply(to: url), together.apply(to: url))
            for text in texts {
                XCTAssertEqual(added.apply(text), together.apply(text), text)
                XCTAssertEqual(added.split(atEndOf: text).length, together.split(atEndOf: text).length, text)
            }
        }
    }

    /// Wherever the cut falls, and in each way the text can hold it.
    func testCuttingTextLeavesNoPartOfASecret() {
        let secret = "s3cret/\"k\"+y"
        let redaction = SecretRedaction(secrets: [secret], coveringBase64: true)
        for text in [secret, #"s3cret\/\"k\"+y"#, "s3cret%2F%22k%22%2By", Data(secret.utf8).base64EncodedString()] {
            for length in 1...(text.utf16.count + 8) {
                let cut = redaction.trimmed("....\(text).....", to: length)
                XCTAssertLessThanOrEqual(cut.utf16.count, length)
                XCTAssertTrue(cut.hasSuffix("…"))
                XCTAssertEqual(cut.trimmingCharacters(in: CharacterSet(charactersIn: ".…•")), "", "\(text) cut to \(length)")
            }
        }
        XCTAssertEqual(redaction.trimmed("..\(secret)", to: 14), "..\(secret)", "Not cut")
        XCTAssertEqual(redaction.trimmed("s3cret or so", to: 9), "s3cret o…", "Only the start of one")
    }

    func testAVeryLongSecretIsFoundAsItIsAndAsJSONHoldsIt() throws {
        let longest = String(repeating: "\"a/ ", count: SecretRedaction.encodedLimit / 4)
        let cases: [(String, Bool)] = [(longest + "\"", false), (longest.trimmingCharacters(in: .whitespaces), true)]
        for (secret, coversEncodings) in cases {
            let redaction = SecretRedaction(secrets: [secret], coveringBase64: true)
            let json = try XCTUnwrap(String(bytes: try JSONEncoder().encode([secret]), encoding: .utf8))
            let escaped = try XCTUnwrap(secret.addingPercentEncoding(withAllowedCharacters: .alphanumerics))
            let base64 = Data(secret.utf8).base64EncodedString()

            XCTAssertEqual(redaction.apply("a: \(secret)."), "a: \(TemplateResolver.mask).")
            XCTAssertEqual(redaction.apply(json), "[\"\(TemplateResolver.mask)\"]")
            XCTAssertEqual(redaction.apply(escaped) == TemplateResolver.mask, coversEncodings)
            XCTAssertEqual(redaction.apply(base64) == TemplateResolver.mask, coversEncodings)
        }
    }

    /// Foundation finds such a secret at the end of a text that holds all but the NUL.
    func testASecretEndingInANULIsMaskedOnlyWhereItsWhole() {
        let redaction = SecretRedaction(secrets: ["abcdef\0"])

        XCTAssertEqual(redaction.apply("\u{E9} abcdef"), "\u{E9} abcdef")
        XCTAssertEqual(redaction.apply("\u{E9} abcdef\0 abcdef"), "\u{E9} \(TemplateResolver.mask) abcdef")
        XCTAssertFalse(SecretText.contains("\u{E9} abcdef", "abcdef\0"))
    }

    /// However long its escaped form is.
    func testATooShortSecretIsLeftAlone() {
        let redaction = SecretRedaction(secrets: ["\u{E9}\n", "/"], coveringBase64: true)

        XCTAssertEqual(redaction.apply(#"a%2Fb caf\u00e9\n"#), #"a%2Fb caf\u00e9\n"#)
    }

    func testASecretBesideACombiningMarkIsMasked() throws {
        let redaction = SecretRedaction(secrets: ["s3cret", "\u{301}mark", "caf\u{E9}"], coveringBase64: true)

        XCTAssertEqual(redaction.apply("a S3cret\u{301} b s3cret"), "a \(TemplateResolver.mask)\u{301} b \(TemplateResolver.mask)")
        XCTAssertEqual(redaction.apply("e\u{301}mark"), "e\(TemplateResolver.mask)")
        XCTAssertEqual(redaction.apply("cafe\u{301}, caf\u{E9}\u{302}"), "\(TemplateResolver.mask), \(TemplateResolver.mask)\u{302}")
        let url = try XCTUnwrap(URL(string: "https://example.test/s3cret%CC%81"))
        XCTAssertEqual(redaction.apply(to: url), "https://example.test/\(TemplateResolver.mask)")
    }

    /// Whatever it's joined with, and with no character left that holds a bit of it.
    func testASecretInsideBase64TextIsMasked() throws {
        let forms = [
            ["+", "/", "="], ["+", "\\/", "="], ["-", "_", "="], ["%2B", "%2F", "%3D"], ["%2b", "%2f", "%3d"],
            ["\\u002B", "/", "="], ["\\u002b", "/", "\\u003d"], ["+", "/", "\\u003d"],
            ["%2B", "/", "%3D"], ["%2b", "/", "%3d"], ["%2B", "\\/", "%3D"], ["%2b", "\\/", "%3d"], ["+", "%2F", "="], ["+", "%2f", "%3d"]
        ]
        for secret in ["key", "?secret", "s3cret?>~??", "pässword", "ünïcode", "élan"] {
            let redaction = SecretRedaction(secrets: [secret], coveringBase64: true)
            for encoding in [String.Encoding.utf8, .isoLatin1] {
                let secretCount = try XCTUnwrap(secret.data(using: encoding)).count
                for before in ["", "w", "uo", "user:"] {
                    for after in ["", "1", "12", "123"] {
                        let encoded = try XCTUnwrap((before + secret + after).data(using: encoding)).base64EncodedString()
                        let kept = after.isEmpty ? 0 : encoded.count - ((before.count + secretCount) * 8 + 5) / 6
                        for form in forms {
                            let text = Self.replacing(["+", "/", "="], with: form, in: encoded)
                            let parts = redaction.apply("\u{2026}Basic \(text)\"").components(separatedBy: TemplateResolver.mask)
                            guard parts.count == 2 else {
                                XCTFail(text)
                                continue
                            }
                            let start = Self.replacing(form, with: ["+", "/", "="], in: parts[0]).dropFirst(7)
                            let rest = Self.replacing(form, with: ["+", "/", "="], in: parts[1]).dropLast()
                            XCTAssertTrue(encoded.hasPrefix(start) && start.count <= before.count * 8 / 6, "\(text): \(start)")
                            XCTAssertTrue(encoded.hasSuffix(rest) && rest.count <= kept, "\(text): \(rest)")
                        }
                    }
                }
            }
        }
    }

    private static func replacing(_ old: [String], with new: [String], in text: String) -> String {
        zip(old, new).reduce(text) { $0.replacingOccurrences(of: $1.0, with: $1.1) }
    }

    func testSecretsJoinedInBase64AreEachMasked() {
        let secrets = ["key", "s3cretpw!", "AKIA12345678", "wJalrXUtnFEMI", "abc123"]
        let redaction = SecretRedaction(secrets: secrets, coveringBase64: true)
        for first in secrets {
            for second in secrets {
                let text = Data((first + second).utf8).base64EncodedString()

                XCTAssertEqual(redaction.apply(text).replacingOccurrences(of: TemplateResolver.mask, with: ""), "", first + second)
            }
        }
    }

    func testASecretInsideALongerOneLeavesNoneOfItInBase64() {
        let redaction = SecretRedaction(secrets: ["key", "long-key-1"], coveringBase64: true)

        XCTAssertEqual(redaction.apply(Data("long-key-1".utf8).base64EncodedString()), TemplateResolver.mask)
    }

    func testOnlyHostLikeSecretsMaskTheirHost() {
        let redaction = redaction(["a": "pw@server", "b": "prod/xyz", "c": "admin:secret", "d": "api.internal:8443/v1"])

        XCTAssertEqual(
            redaction.apply("A server with the specified hostname could not be found at /products by admin."),
            "A server with the specified hostname could not be found at /products by admin."
        )
        XCTAssertEqual(redaction.apply("Could not reach API.INTERNAL."), "Could not reach \(TemplateResolver.mask).")
    }
}
