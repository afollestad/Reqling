import ReqlingScriptProtocol
import XCTest

final class SecretScanTests: XCTestCase {
    private func found(_ secrets: [String], in text: String) -> [String] {
        SecretScan(secrets.map { Array($0.utf8) }).found(in: Array(text.utf8)).sorted().map { secrets[$0] }
    }

    func testASecretIsFoundAfterNearlyMatching() {
        XCTAssertEqual(found(["aaaab"], in: "aaaaaaab"), ["aaaab"])
        XCTAssertEqual(found(["abcabcabd"], in: "abcabcabcabd"), ["abcabcabd"])
        XCTAssertEqual(found(["aabaaabb"], in: "aabaaabaaabb"), ["aabaaabb"])
        XCTAssertEqual(found(["aaaab", "abcabd"], in: "aaaaabcabcaabcab"), ["aaaab"])
    }

    func testEverySecretATextHoldsIsFound() {
        XCTAssertEqual(found(["token", "tok", "ken", "token-1", "oke"], in: "a token here"), ["token", "tok", "ken", "oke"])
        XCTAssertEqual(found(["abc"], in: "ab"), [])
        XCTAssertEqual(found(["", "ab", "abc"], in: "abc"), ["abc"])
    }

    func testTheStartATextEndsWithIsTheLongest() {
        let secrets = Self.texts(ofLengths: 3...6)
        let scan = SecretScan(secrets.map { Array($0.utf8) })

        for text in Self.texts(ofLengths: 7...7) {
            let expected = secrets.map { secret in (3..<max(3, secret.count)).last { text.hasSuffix(secret.prefix($0)) } }
            let starts = scan.starts(atEndOf: Array(text.utf8))
            XCTAssertEqual(secrets.indices.map { starts[$0] }, expected, text)
        }
    }

    func testItFindsWhatSearchingForEachDoes() {
        let texts = Self.texts(ofLengths: 3...6)
        let scan = SecretScan(texts.map { Array($0.utf8) })

        for text in Self.texts(ofLengths: 11...11) {
            let expected = texts.indices.filter { text.contains(texts[$0]) }
            XCTAssertEqual(scan.found(in: Array(text.utf8)).sorted(), expected, text)
        }
    }

    /// Every text of two letters, which hold each way a start can overlap itself.
    private static func texts(ofLengths lengths: ClosedRange<Int>) -> [String] {
        lengths.flatMap { length in
            (0..<(1 << length)).map { bits in String((0..<length).map { bits >> $0 & 1 == 0 ? "a" : "b" }) }
        }
    }
}
