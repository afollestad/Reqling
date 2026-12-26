import Foundation
import ReqlingYAML
import XCTest

/// YAML read into JSON's model: order, YAML 1.2 typing, merge keys, limits, and errors.
final class YAMLValueTests: XCTestCase {
    private func parse(_ text: String) throws -> YAMLValue {
        try YAML.parse(text)
    }

    func testMappingsKeepTheirOrderAndKeysTheirText() throws {
        let value = try parse("""
        zeta: 1
        alpha: 2
        200: ok
        [a, b]: list key
        """)

        guard case .object(let members) = value else {
            return XCTFail("a mapping")
        }
        XCTAssertEqual(members.map(\.key), ["zeta", "alpha", "200", #"["a","b"]"#])
        XCTAssertEqual(value["200"], .string("ok"))
    }

    func testPlainScalarsAreTypedByYAML12NotYAML11() throws {
        let value = try parse("""
        - yes
        - on
        - NO
        - true
        - FALSE
        - ~
        -
        - null
        - 012
        - +1
        - 1.10
        - .5
        - 2.
        - -1.5e+3
        - 0x1F
        - 0o17
        - 1_000
        - 12345678901234567890
        - .inf
        - 2024-01-01
        - "123"
        - !!str 123
        - !!int "42"
        - 'quoted: yes'
        """)

        XCTAssertEqual(value, .array([
            .string("yes"), .string("on"), .string("NO"), .bool(true), .bool(false), .null, .null, .null,
            .number("12"), .number("1"), .number("1.10"), .number("0.5"), .number("2"), .number("-1.5e3"),
            .number("31"), .number("15"), .string("1_000"), .number("12345678901234567890"), .string(".inf"),
            .string("2024-01-01"), .string("123"), .string("123"), .number("42"), .string("quoted: yes")
        ]))
    }

    func testMergeKeysSpliceInWithTheMappingsOwnKeysWinning() throws {
        let value = try parse("""
        base: &base {a: 1, b: 2}
        more: &more {b: 3, c: 4}
        child:
          b: own
          <<: [*base, *more]
          d: 5
        literal:
          "<<": kept
        single: {<<: *base, b: own, 1: first, "1": last}
        shared:
          <<: [*base, *more]
        """)

        XCTAssertEqual(value["child"], .object([
            YAMLMember(key: "b", value: .string("own")),
            YAMLMember(key: "a", value: .number("1")),
            YAMLMember(key: "c", value: .number("4")),
            YAMLMember(key: "d", value: .number("5"))
        ]))
        XCTAssertEqual(value["literal"], .object([YAMLMember(key: "<<", value: .string("kept"))]), "A quoted << is a key")
        XCTAssertEqual(value["single"], .object([
            YAMLMember(key: "a", value: .number("1")),
            YAMLMember(key: "b", value: .string("own")),
            YAMLMember(key: "1", value: .string("last"))
        ]))
        XCTAssertEqual(value["shared"], .object([
            YAMLMember(key: "a", value: .number("1")),
            YAMLMember(key: "b", value: .number("2")),
            YAMLMember(key: "c", value: .number("4"))
        ]))
    }

    func testAnAliasBombStopsAtTheBudget() {
        var text = "a: &a [x, x, x, x, x, x, x, x, x, x]\n"
        for level in 1...9 {
            let items = Array(repeating: "*\(level == 1 ? "a" : "l\(level - 1)")", count: 10).joined(separator: ", ")
            text += "l\(level): &l\(level) [\(items)]\n"
        }

        XCTAssertThrowsError(try YAML.parse(text)) { error in
            XCTAssertEqual(error as? YAMLError, .tooLarge)
        }
    }

    func testAnAliasBombInAKeyStopsAtTheBudget() {
        var text = "- &l0 [x, x]\n"
        for level in 1...40 {
            text += "- &l\(level) [*l\(level - 1), *l\(level - 1)]\n"
        }

        for key in ["- *l40 : 1", "- ? [*l40]\n  : 1", "- {*l40 : 1}", "- <<: {*l40 : 1}"] {
            XCTAssertThrowsError(try YAML.parse(text + key), key) { error in
                XCTAssertEqual(error as? YAMLError, .tooLarge, key)
            }
        }
        let small = "a: &a [x, x, x]\n*a : 1"
        XCTAssertNoThrow(try YAML.parse(small, maximumSize: 11))
        XCTAssertThrowsError(try YAML.parse(small, maximumSize: 10), "The key's own alias counts")
    }

    func testLongTextCountsEachTimeAnAliasRepeatsIt() {
        let text = "- &a \(String(repeating: "x", count: 1_600))\n"

        for alias in ["- *a\n", "- {*a : 1}\n", "- <<: {b: *a}\n"] {
            XCTAssertNoThrow(try YAML.parse(text + String(repeating: alias, count: 8), maximumSize: 1_000), alias)
            XCTAssertThrowsError(try YAML.parse(text + String(repeating: alias, count: 10), maximumSize: 1_000), alias) { error in
                XCTAssertEqual(error as? YAMLError, .tooLarge, alias)
            }
        }
    }

    /// As an OpenAPI file written by hand shares its error responses among its operations.
    func testBlocksSharedThroughAnchorsStayWithinTheBudget() {
        let description = String(repeating: "Refused. ", count: 12)
        let errors = (400..<406).map { "  '\($0)': {description: \(description), headers: {X-Request-ID: {schema: {type: string}}}}\n" }
        let operations = (0..<2_000).map { "op\($0): {<<: *errors, '200': {description: OK}}\n" }

        XCTAssertNoThrow(try parse("errors: &errors\n" + errors.joined() + operations.joined()))
    }

    func testAliasesStandForWhatTheirAnchorLastNamed() throws {
        let value = try parse("""
        first: &a 012
        list: &list [*a, "*a", 2*3, '*']
        *a : by alias
        second: &a
          "*": "a * b" # *a
        again: *list
        now: *a
        *list : by list
        text: |
          *a and \u{E000}
        escaped: "\\uE001 \\U0000e002"
        star: &star "x*"
        *star : *star
        &own key : *own
        """)

        let list = YAMLValue.array([.number("12"), .string("*a"), .string("2*3"), .string("*")])
        let second = YAMLValue.object([YAMLMember(key: "*", value: .string("a * b"))])
        XCTAssertEqual(value, .object([
            YAMLMember(key: "first", value: .number("12")),
            YAMLMember(key: "list", value: list),
            YAMLMember(key: "012", value: .string("by alias")),
            YAMLMember(key: "second", value: second),
            YAMLMember(key: "again", value: list),
            YAMLMember(key: "now", value: second),
            YAMLMember(key: #"[12,"*a","2*3","*"]"#, value: .string("by list")),
            YAMLMember(key: "text", value: .string("*a and \u{E000}\n")),
            YAMLMember(key: "escaped", value: .string("\u{E001} \u{E002}")),
            YAMLMember(key: "star", value: .string("x*")),
            YAMLMember(key: "x*", value: .string("x*")),
            YAMLMember(key: "key", value: .string("key"))
        ]))
    }

    /// Counting the document's own mapping or list, 100 levels read and 101 don't, however they're reached.
    func testNestingStopsAtTheLimit() async throws {
        func lists(_ depth: Int, around inner: String = "") -> String {
            String(repeating: "[", count: depth) + inner + String(repeating: "]", count: depth)
        }
        func chain(_ length: Int) -> String {
            "- &l1 []\n" + (2...length).map { "- &l\($0) [*l\($0 - 1)]\n" }.joined()
        }
        let half = "a: &a \(lists(50))\n"
        let nested: [(String, (Int) -> String)] = [
            ("in the text", { "a: \(lists($0 - 1))" }),
            ("through an alias", { "\(half)b: \(lists($0 - 51, around: "*a"))" }),
            ("in a key", { "\(half)? \(lists($0 - 51, around: "*a"))\n: b" }),
            ("through a chain of aliases", { chain($0 - 1) }),
            ("beside a shallow sibling", { "a: &a [\(lists(49)), x]\nb: \(lists($0 - 51, around: "*a"))" }),
            ("after a deeper sibling", { "a: \(lists(60))\nb: &b []\nc: \(lists($0 - 2, around: "*b"))" })
        ]
        for (name, text) in nested {
            XCTAssertNoThrow(try parse(text(100)), name)
            XCTAssertThrowsError(try parse(text(101)), name) { error in
                XCTAssertEqual((error as? YAMLError)?.message, "It nests more than 100 levels deep.", name)
            }
        }
        // About as deep as libyaml reads, on a task's small stack.
        let deepest = String(repeating: "[a: ", count: 990) + "x" + String(repeating: "]", count: 990)
        let result = await Task.detached { Result { try YAML.parse(deepest) } }.value
        XCTAssertThrowsError(try result.get()) { error in
            XCTAssertEqual((error as? YAMLError)?.message, "It nests more than 100 levels deep.")
        }
    }

    func testAnAliasThatNamesNothingSaysWhere() {
        XCTAssertThrowsError(try parse("a: 1\nb: *c")) { error in
            XCTAssertEqual(error as? YAMLError, YAMLError(message: "It has an alias that names nothing.", line: 2, column: 4))
        }
        for text in ["a: 1\nb: *.js", "a: 1\nb: *", "a: &c 1\nb: *c d", "a: &c 1\nb: !!str *c", "a: &c 1\nb: &d *c"] {
            XCTAssertThrowsError(try parse(text), text) { error in
                XCTAssertEqual((error as? YAMLError)?.line, 2, text)
            }
        }
    }

    /// Neither of these keys is less than the other to Yams, which finds that out twice at each level when it sorts them.
    func testRepeatedNestedKeysAreAnError() {
        func key(_ depth: Int, _ inner: String) -> String {
            "? " + String(repeating: "[", count: depth) + inner + String(repeating: "]", count: depth) + "\n"
        }

        for depth in [2, 90] {
            let text = [key(depth, "a"), key(depth, "{}"), key(depth, "{}"), key(depth, "a")].joined()
            XCTAssertThrowsError(try parse(text)) { error in
                XCTAssertEqual((error as? YAMLError)?.line, 3)
            }
        }
    }

    /// Each level escapes the quotes of the key inside it, so the text doubles.
    func testNestedKeysCountTheirTextTowardTheBudget() {
        func text(_ depth: Int) -> String {
            String(repeating: "{", count: depth) + "a" + String(repeating: "}", count: depth)
        }

        XCTAssertNoThrow(try parse(text(12)))
        XCTAssertThrowsError(try parse(text(24))) { error in
            XCTAssertEqual(error as? YAMLError, .tooLarge)
        }
        // Fourteen values, and 82 bytes of text for the key.
        let aliased = "- &a \"\\u0001\"\n- ? [*a, *a, *a, *a, *a, *a, *a, *a, *a]\n  : 1"
        XCTAssertNoThrow(try YAML.parse(aliased, maximumSize: 19))
        XCTAssertThrowsError(try YAML.parse(aliased, maximumSize: 18))
    }

    func testTagDirectivesAreLimitedInLengthAndNumber() throws {
        func text(_ directives: Int, length: Int = 20) -> String {
            let lines = (0..<directives).map { index in
                let start = "%TAG !e\(index)! tag:"
                return start + String(repeating: "x", count: length - start.count) + "\n"
            }
            return "# tags\n" + lines.joined() + "--- [!e0!a 1, !!str 2, !e0!b {c: d}]\n"
        }

        let value = YAMLValue.array([.string("1"), .string("2"), .object([YAMLMember(key: "c", value: .string("d"))])])
        XCTAssertEqual(try YAML.parseAll(text(100) + "...\n" + text(1, length: 200)), [value, value])
        // Only a line can start a document; the bytes that end these three also end U+0085, U+2028 and U+2029.
        let commented = text(101).replacingOccurrences(of: "%TAG !e50!", with: "# Å---\n# è---\n# é---\n%TAG !e50!")
        for (text, line) in [
            (text(101), 102), (commented, 105), (text(1, length: 201), 2), (text(101).replacingOccurrences(of: "\n", with: "\u{85}"), 102),
            (text(101).replacingOccurrences(of: "\n", with: "\u{2028}"), 102), (text(101).replacingOccurrences(of: "\n", with: "\r"), 102)
        ] {
            XCTAssertThrowsError(try parse(text)) { error in
                XCTAssertEqual(error as? YAMLError, YAMLError(message: "It defines too many tags, or one too long to read.", line: line))
            }
        }
    }

    func testBlanksAreLimitedByTheirLongestRunTimesHowManyRunsThereAre() throws {
        // A run in the value and one after each word: about 50,000 in all.
        func text(_ run: String, longest: Int) -> String {
            "# x\na: x\n\(String(repeating: run, count: longest))\(String(repeating: "x ", count: 49_999))"
        }

        XCTAssertNoThrow(try parse(text(" ", longest: 70_000)))
        for run in [" ", "\n", "\r", "\t ", "\u{85}", "\u{2028}", "\u{2029}"] {
            XCTAssertThrowsError(try parse(text(run, longest: 81_000 / run.utf8.count)), run.debugDescription) { error in
                XCTAssertEqual(error as? YAMLError, YAMLError(message: "It has too many blanks in a row to read.", line: 2), run.debugDescription)
            }
        }
    }

    /// `é` and `à` as one character and as two, which `String` takes for the same.
    func testTextIsComparedByItsBytes() throws {
        let value = try parse("caf\u{E9}: 1\ncafe\u{301}: 2\n<<: {\u{E9}: 3, e\u{301}: 4, a\u{300}: 5, \u{E0}: 6}\ne\u{301}: 7")

        guard case .object(let members) = value else {
            return XCTFail("a mapping")
        }
        XCTAssertEqual(
            members.map { Array($0.key.utf8) },
            ["caf\u{E9}", "cafe\u{301}", "\u{E9}", "a\u{300}", "\u{E0}", "e\u{301}"].map { Array($0.utf8) }
        )
        XCTAssertEqual(members.map(\.value), ["1", "2", "3", "5", "6", "7"].map(YAMLValue.number))
        XCTAssertEqual(value["cafe\u{301}"], .number("2"))
    }

    func testErrorsSayWhere() {
        XCTAssertThrowsError(try parse("a: 1\nb: [2\nc: 3")) { error in
            let error = error as? YAMLError
            XCTAssertNotNil(error?.line)
            XCTAssertEqual(error?.errorDescription?.hasPrefix("Line "), true)
        }
        XCTAssertThrowsError(try parse("a: 1\na: 2")) { error in
            XCTAssertEqual((error as? YAMLError)?.message, "A mapping repeats the key “a”.")
        }
        XCTAssertThrowsError(try parse("[a, 1]: 1\n? - a\n  - 1\n: 2")) { error in
            XCTAssertEqual(error as? YAMLError, YAMLError(message: "A mapping repeats the key “[\"a\",1]”.", line: 2, column: 3))
        }
        let long = String(repeating: "k", count: 101)
        XCTAssertThrowsError(try parse("\(long): 1\n\(long): 2")) { error in
            XCTAssertEqual((error as? YAMLError)?.message, "A mapping repeats the key “\(long.dropLast())…”.")
        }
        XCTAssertThrowsError(try parse("é: 1\r\nb: \u{1}")) { error in
            XCTAssertEqual((error as? YAMLError)?.line, 2)
        }
        XCTAssertThrowsError(try parse("a: 1\n---\nb: 2"), "One document was expected")
        XCTAssertThrowsError(try YAML.parse(Data("\u{FEFF}a: b: c".utf8)), "A byte order mark takes no column") { error in
            XCTAssertEqual((error as? YAMLError)?.column, 5)
        }
        XCTAssertThrowsError(try YAML.parse(Data([0xFF, 0xFE, 0x00])))
        XCTAssertEqual(try YAML.parseAll(Data("\u{FEFF}\u{FEFF}--- 1\n--- 2".utf8)), [.number("1"), .number("2")])
    }

    func testJSONReadsAsJSONMeansIt() throws {
        let value = try YAML.parse(Data(#"{"name": "Ada 😀", "id": 007, "tags": [], "nested": {"ok": null}}"#.utf8))

        XCTAssertEqual(value.jsonText(), #"{"name":"Ada 😀","id":7,"tags":[],"nested":{"ok":null}}"#)
    }

    func testTextAfterAZeroByteIsKept() throws {
        XCTAssertEqual(try parse(#"{"a\0b": "c\0d", "a\0e": 1}"#).jsonText(), #"{"a\u0000b":"c\u0000d","a\u0000e":1}"#)
    }

    func testStreamsReadEachDocument() throws {
        XCTAssertEqual(try YAML.parseAll("a: 1\n---\n- 2\n"), [.object([YAMLMember(key: "a", value: .number("1"))]), .array([.number("2")])])
        XCTAssertEqual(try YAML.parse(""), .null)
    }

    func testEmittingQuotesWhatWouldReadBackAsSomethingElse() throws {
        let value = YAMLValue.object([
            YAMLMember(key: "yes", value: .string("no")),
            YAMLMember(key: "version", value: .string("1.0")),
            YAMLMember(key: "count", value: .number("3")),
            YAMLMember(key: "empty", value: .string("")),
            YAMLMember(key: "date", value: .string("2024-01-01")),
            YAMLMember(key: "note", value: .string("line one\nline two")),
            YAMLMember(key: "list", value: .array([.bool(true), .null, .string("plain text")])),
            YAMLMember(key: "nested", value: .object([YAMLMember(key: "a: b", value: .string("#hash"))]))
        ])

        let text = value.yamlText()

        XCTAssertEqual(try YAML.parse(text), value, text)
        XCTAssertTrue(text.contains("count: 3\n"), text)
        XCTAssertTrue(text.contains("- plain text\n"), text)
        XCTAssertTrue(text.contains("note: |"), text)
        XCTAssertFalse(text.contains("!!"), text)
    }

    func testAStreamEmitsEachDocumentAfterAMarker() throws {
        let documents: [YAMLValue] = [.object([YAMLMember(key: "a", value: .number("1"))]), .array([.number("2")])]

        let text = try XCTUnwrap(YAML.text(documents))

        XCTAssertEqual(try YAML.parseAll(text), documents)
        XCTAssertTrue(text.hasPrefix("---"), text)
    }

    /// Each alone within the parser's budget.
    func testWhatAliasesExpandToIsWrittenOnlyWithinALimit() throws {
        func nested(_ value: YAMLValue, levels: Int) -> YAMLValue {
            (0..<levels).reduce(value) { value, _ in .array([value]) }
        }
        let wide = { (count: Int) in YAMLValue.array(Array(repeating: .null, count: count)) }
        let lines = { (count: Int) in YAMLValue.string(String(repeating: "x\n", count: count)) }
        let long = String(repeating: "x", count: 4_200_000)

        for (name, small, large) in [
            ("values", wide(100_000), wide(125_000)),
            ("levels", nested(wide(15_000), levels: 90), nested(wide(20_000), levels: 90)),
            ("lines", nested(lines(20_000), levels: 90), nested(lines(24_000), levels: 90))
        ] {
            XCTAssertNotNil(YAML.text([small]), name)
            XCTAssertNil(YAML.text([large]), name)
            XCTAssertNil(YAML.text([small, small]), name)
            XCTAssertNotNil(YAML.text([large], sourceSize: 100_000), name)
        }
        XCTAssertNil(YAML.text([.string(long)]))
        XCTAssertNil(YAML.text([.number(String(repeating: "7", count: 4_200_000))]))
        XCTAssertNil(YAML.text([.object([YAMLMember(key: long, value: .null)])]))
        XCTAssertEqual(wide(125_000).yamlText(), wide(125_000).jsonText())
    }
}
