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

    /// Every text of two letters is short enough to hold each way a start can overlap itself.
    func testItFindsWhatSearchingForEachDoes() {
        let texts = (3...6).flatMap { length in
            (0..<(1 << length)).map { bits in String((0..<length).map { bits >> $0 & 1 == 0 ? "a" : "b" }) }
        }
        let scan = SecretScan(texts.map { Array($0.utf8) })

        for bits in 0..<(1 << 11) {
            let text = String((0..<11).map { bits >> $0 & 1 == 0 ? "a" : "b" })
            let expected = texts.indices.filter { text.contains(texts[$0]) }
            XCTAssertEqual(scan.found(in: Array(text.utf8)).sorted(), expected, text)
        }
    }
}
