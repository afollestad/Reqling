import Foundation
@testable import ReqlingKit
import ReqlingScriptProtocol
import ReqlingTemplating
import XCTest

/// Escapes in the URL's own text, which is sent as typed wherever that's valid.
extension HTTPRequestBuilderTests {
    func testEscapesInAURLStayAsTypedBesideCharactersThatNeedEscaping() throws {
        let urls = [
            "https://api.test/a%20b/é": "https://api.test/a%20b/%C3%A9",
            "https://api.test/a%2Fb/{x}": "https://api.test/a%2Fb/%7Bx%7D",
            "https://api.test/a%20b?tags[]=c%26d&e=f g": "https://api.test/a%20b?tags%5B%5D=c%26d&e=f%20g",
            "https://api.test?q=é%26#é%20#1": "https://api.test?q=%C3%A9%26#%C3%A9%20%231",
            "https://api.test/50%/%zz/%4": "https://api.test/50%25/%25zz/%254",
            "https://ü:p%40é@api.test/x": "https://%C3%BC:p%40%C3%A9@api.test/x",
            "https://me:p@ss^1@api.test/x": "https://me:p%40ss%5E1@api.test/x",
            "https://me@corp:a:b%20é@api.test/x": "https://me%40corp:a%3Ab%20%C3%A9@api.test/x",
            "https://:p%20é@api.test/x": "https://:p%20%C3%A9@api.test/x",
            "https://bücher.example/é%20": "https://xn--bcher-kva.example/%C3%A9%20",
            "http://[::1]:8080/é%20": "http://[::1]:8080/%C3%A9%20"
        ]
        for (typed, sent) in urls {
            let prepared = try HTTPRequestBuilder.prepare(HTTPRequestSpec(url: typed), context: context())

            XCTAssertEqual(prepared.urlRequest.url?.absoluteString, sent)
        }
    }

    func testASecretInAScriptsURLIsMaskedAsItGoesOut() throws {
        for secret in ["tk@6%4b568", "a:b%20c$", "tkZ%20& f0", "a@b%20&c d"] {
            for url in ["https://me:\(secret)@api.test/x", "https://api.test/a/\(secret)/b", "https://api.test/?q=1#\(secret)"] {
                let prepared = try HTTPRequestBuilder.prepareLiteral(
                    ScriptFetchRequest(method: "GET", url: url),
                    defaults: HTTPRequestDefaults(),
                    userAgent: "test",
                    redaction: SecretRedaction(secrets: [secret])
                )

                XCTAssertEqual(prepared.summary.url, url.replacingOccurrences(of: secret, with: TemplateResolver.mask))
            }
        }
    }

    func testAPathVariablesEscapesStayBesideCharactersThatNeedEscaping() throws {
        let spec = HTTPRequestSpec(url: "https://api.test/é/:name", pathVariables: [KeyValuePair(key: "name", value: "a/b é")])

        let prepared = try HTTPRequestBuilder.prepare(spec, context: context())

        XCTAssertEqual(prepared.urlRequest.url?.absoluteString, "https://api.test/%C3%A9/a%2Fb%20%C3%A9")
    }
}
