@testable import ReqlingGraphQLEngine
@testable import ReqlingKit
import Synchronization
import XCTest

/// Documents and schemas that would keep the checker busy: what is refused, and how a check ends early.
extension GraphQLDocumentValidatorTests {
    private static let sdl = "type Query { a(x: Int): Int @deprecated b(x: Int): Int }"
    private static let tooMany = "This document has too many variables, fragments, directives or arguments to check."
    private static let tooLong = "This document takes too long to check, so it may have other problems."
    /// Enough line breaks to let a rule name about 600 nodes at once.
    private static let padding = String(repeating: "\n", count: 155_700)

    func testACheckOutOfTimeKeepsWhatItFound() throws {
        var found: [Int] = []
        for nodes in 0... {
            let checker = try GraphQLDocumentChecker(sdl: Self.sdl) {
                let checks = Counter()
                return { checks.next() > nodes }
            }
            let problems = checker.problems(in: "{ x y a }")
            found.append(problems.count { $0.kind != .unchecked })
            guard problems.contains(where: { $0.message == Self.tooLong && $0.kind == .unchecked }) else {
                break
            }
        }

        XCTAssertEqual(found.first, 0)
        XCTAssertEqual(found, found.sorted())
        XCTAssertEqual(Set(found), [0, 1, 2, 3], "Two unknown fields, then a deprecated one")
    }

    /// A document can be one step for a rule, and GraphQLSwift walks it to the end whatever the rules say.
    func testEveryWalkLooksAtTheClockAtEachInputField() throws {
        let sdl = "scalar JSON type Query { a(input: I, json: JSON): Int } input I { b: Int c: Int }"
        func looks(at document: String) throws -> Int {
            let checks = Counter()
            let checker = try GraphQLDocumentChecker(sdl: sdl) { { checks.next() < 0 } }
            XCTAssertEqual(checker.problems(in: document), [])
            return checks.next()
        }

        let walks = 3
        XCTAssertGreaterThanOrEqual(try looks(at: "{ a(input: {b: 1, c: 2}) }"), try looks(at: "{ a(json: {b: 1, c: 2}) }") + 2 * walks)
    }

    func testRunningOutOfTimeAmongInputFieldsFindsNoProblems() throws {
        let sdl = "type Query { a(input: I): Int } input I { b: Int! in: I }"
        var stopped = 0
        while true {
            let checker = try GraphQLDocumentChecker(sdl: sdl) { [stopped] in
                let checks = Counter()
                return { checks.next() > stopped }
            }
            let messages = checker.problems(in: "query Q($v: Int!) { a(input: {b: $v, in: {b: 1, in: {b: $v}}}) }").map(\.message)
            guard !messages.isEmpty else {
                break
            }
            XCTAssertEqual(messages, [Self.tooLong], "After \(stopped) looks at the clock")
            stopped += 1
        }
        XCTAssertGreaterThan(stopped, 0)
    }

    func testDefinitionsLeftOutStopBeingNamedOnceTimeIsUp() throws {
        let checker = try GraphQLDocumentChecker(sdl: Self.sdl) { { true } }

        XCTAssertEqual(checker.problems(in: "query A { b } query A { b } { b } { b } scalar S").map(\.message), [Self.tooLong])
    }

    func testEachDefinitionOfASchemaIsNamed() throws {
        let checker = try GraphQLDocumentChecker(sdl: Self.sdl) { { false } }
        let query = "query Q($i: I) { b(x: 1) c } schema { query: Q } type T { b: X } extend type E { b: Int } input I { b: Int }"

        let messages = checker.problems(in: query).map(\.message)

        for name in ["schema", #""T""#, #""E""#, #""I""#] {
            XCTAssertEqual(messages.count { $0 == "The \(name) definition is not executable." }, 1, name)
        }
        XCTAssertTrue(messages.contains { $0.hasPrefix("Cannot query field \"c\"") }, "The rest is still checked")
        XCTAssertFalse(messages.contains { $0.contains("\"X\"") }, "What they hold isn't")
    }

    func testAnOperationWithTooManyVariablesSaysSo() throws {
        let checker = try GraphQLDocumentChecker(sdl: Self.sdl) { { false } }
        func messages(_ document: String) -> [String] {
            checker.problems(in: document + Self.padding).map(\.message)
        }
        func uses(_ count: Int) -> String {
            String(repeating: "b(x: $v) ", count: count)
        }

        XCTAssertEqual(messages("query Q($v: Int, $w: Int) { \(uses(299)) b(x: $w) }"), [])
        XCTAssertEqual(messages("query Q($v: Int) { \(uses(301)) }"), [Self.tooMany])
        XCTAssertEqual(messages("query Q($v: Int, $w: Int, $x: Int) { \(uses(300)) }"), [Self.tooMany], "Unused ones are named too")
        XCTAssertEqual(messages("query Q($v: Int) @live(x: [\(String(repeating: "$v ", count: 302))]) { b }"), [Self.tooMany])
        let fragments = "fragment F on Query { ...G ...G \(uses(100)) } fragment G on Query { \(uses(200)) }"
        XCTAssertEqual(messages("query A($v: Int) { ...F } query B($v: Int) { ...F } " + fragments), [], "Each operation is a step of its own")
        XCTAssertEqual(messages("query A($v: Int) { b } query B($v: Int) { b(x: $v) ...F } " + fragments), [Self.tooMany])

        let stopped = try GraphQLDocumentChecker(sdl: Self.sdl) { { true } }
        XCTAssertEqual(stopped.problems(in: "query Q($v: Int) { \(uses(301)) }" + Self.padding).map(\.message), [Self.tooLong])
    }

    func testTooManyFragmentsOrSpreadsInACycleSaySo() throws {
        // Out of time, so that what isn't refused stops there.
        let checker = try GraphQLDocumentChecker(sdl: Self.sdl) { { true } }
        func messages(_ document: String) -> [String] {
            checker.problems(in: document + Self.padding).map(\.message)
        }
        func unused(_ count: Int) -> String {
            (0..<count).map { "fragment F\($0) on Query { b } " }.joined()
        }
        func cycle(_ spreads: Int) -> String {
            "fragment F on Query { ...G } fragment G on Query { \(String(repeating: "...F ", count: spreads)) }"
        }

        XCTAssertEqual(messages("{ b } " + unused(600)), [Self.tooLong])
        XCTAssertEqual(messages("{ b } " + unused(601)), [Self.tooMany])
        XCTAssertEqual(messages("{ ...F } " + cycle(299)), [Self.tooLong])
        XCTAssertEqual(messages("{ ...F } " + cycle(300)), [Self.tooMany])
        func thirty(_ name: String, spreading spread: String) -> String {
            (0..<30).map { "fragment \(name)\($0) on Query { \(String(repeating: "...\(spread) ", count: 10)) } " }.joined()
        }
        let around = thirty("Before", spreading: "F") + thirty("After", spreading: "E") + "fragment E on Query { b } "
        let loop = "fragment F on Query { ...F \((0..<30).map { "...After\($0) " }.joined())}"
        XCTAssertEqual(messages("{ ...Before0 } " + around + loop), [Self.tooLong], "Only those in the cycle count")
        XCTAssertEqual(messages("{ b } fragment F on Query { \(String(repeating: "...G ", count: 700)) } fragment G on Query { b }"), [Self.tooLong])
    }

    func testARepeatedDirectiveArgumentOrVariableSaysSo() throws {
        // Out of time, so that what isn't refused stops there.
        let checker = try GraphQLDocumentChecker(sdl: Self.sdl) { { true } }
        func messages(_ document: String) -> [String] {
            checker.problems(in: document + Self.padding).map(\.message)
        }
        func repeated(_ text: String, _ count: Int) -> String {
            String(repeating: text + " ", count: count)
        }

        let holders: [(Int, (Int) -> String)] = [
            (300, { "{ b \(repeated("@live", $0)) }" }),
            (300, { "{ a { ... \(repeated("@live", $0)) { b } } }" }),
            (300, { "{ ...F \(repeated("@live", $0)) } fragment F on Query { b }" }),
            (300, { "{ ...F } fragment F on Query \(repeated("@live", $0)) { b }" }),
            (300, { "query Q \(repeated("@live", $0)) { b }" }),
            (300, { "query Q($v: Int \(repeated("@live", $0))) { b(x: $v) }" }),
            (601, { "{ b(\(repeated("x: 1", $0))) }" }),
            (601, { "{ ...F } fragment F on Query { b(\(repeated("x: 1", $0))) }" }),
            (601, { "{ ... on Query { b @live(\(repeated("x: 1", $0))) } }" }),
            (601, { "query Q(\(repeated("$v: Int", $0))) { b(x: $v) }" })
        ]
        for (most, document) in holders {
            XCTAssertEqual(messages(document(most)), [Self.tooLong], document(1))
            XCTAssertEqual(messages(document(most + 1)), [Self.tooMany], document(1))
        }
        XCTAssertEqual(messages("{ \(repeated("b(x: 1) @live", 700)) }"), [Self.tooLong], "Only one list counts at a time")
    }

    func testANoteAboutTheWholeCheckShowsWhereATemplateNamesIt() {
        let chain = (2...101).map { "fragment F\($0) on Root { \($0 == 101 ? "__typename" : "...F\($0 + 1)") } " }.joined()
        let query = "{ ...{{first}} } fragment {{first}} on Root { ...F2 } " + chain

        XCTAssertEqual(validator.diagnostics(for: query).map(\.message), ["This document's fragments lead too deep into one another to check."])
    }

    func testASchemaWithTooManyTypesIsRefused() async {
        func exceeds(_ sdl: String) -> Bool {
            GraphQLLimit.exceeded(by: GraphQLLexer.tokens(in: sdl, readsTemplates: false)) != nil
        }
        let scalars = (0..<10_000).map { "scalar S\($0) " }.joined()
        let extensions = String(repeating: "extend type Q { type: Int } ", count: 5000)
        XCTAssertFalse(exceeds(scalars))
        XCTAssertFalse(exceeds(extensions))
        XCTAssertTrue(exceeds(extensions + "scalar S"))

        do {
            _ = try await GraphQLTypeSystem.loading(schemaFile: Data((scalars + "type Query { a: Int }").utf8))
            XCTFail("Loaded a schema with too many types")
        } catch {
            XCTAssertEqual(error.message, "The schema has more than 10000 types and extensions, too many to read.")
        }

        let types = (0...10_000).map { GraphQLTypeSystem.NamedType(name: "S\($0)", kind: .scalar) }
        let validator = GraphQLDocumentValidator(typeSystem: GraphQLTypeSystem(rootTypes: [:], types: types))
        XCTAssertEqual(validator.diagnostics(for: "{ nmae }"), [])
        XCTAssertEqual(
            validator.issue,
            "Only syntax is checked: the schema could not be rebuilt for validation (it has more than 10000 types and extensions, too many to check)."
        )
    }

    func testACancelledCheckEndsEarly() async throws {
        let validator = try XCTUnwrap(validator)
        let checker = try GraphQLDocumentChecker(sdl: Self.sdl) { { false } }
        let (waited, running) = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return (await validator.check("{ nmae }"), checker.problems(in: "{ x y }").map(\.message))
        }.value

        XCTAssertEqual(waited, [])
        XCTAssertEqual(running, [Self.tooLong])
        let found = await validator.check("{ nmae }")
        XCTAssertEqual(found.count, 1)
    }
}

private final class Counter: Sendable {
    private let count = Atomic(0)

    func next() -> Int {
        count.add(1, ordering: .relaxed).newValue
    }
}
