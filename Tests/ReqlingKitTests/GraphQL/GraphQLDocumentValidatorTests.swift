import Foundation
@testable import ReqlingKit
import XCTest

/// Diagnostics for queries against the fixture schema: what GraphQLSwift reports, placed on what the problem names,
/// with `{{templates}}` read as what they stand for.
final class GraphQLDocumentValidatorTests: XCTestCase {
    private var schema: GraphQLTypeSystem!
    private(set) var validator: GraphQLDocumentValidator!

    override func setUp() async throws {
        try await super.setUp()
        schema = try await GraphQLTypeSystem.loading(schemaFile: Data(GraphQLOracle.fixtureSDL.utf8)).typeSystem
        validator = GraphQLDocumentValidator(typeSystem: schema)
    }

    /// The corpus uses deprecated elements on purpose; those are warnings, never errors.
    func testAValidCorpusHasNoErrors() {
        for query in GraphQLAnalysisOracleTests.corpus {
            XCTAssertEqual(validator.diagnostics(for: query).filter { $0.severity == .error }, [], query)
        }
    }

    func testAMisspelledFieldIsMarkedAtItsNameWithASuggestion() throws {
        let query = "{ me { nmae } }"

        let diagnostic = try XCTUnwrap(validator.diagnostics(for: query).first)

        XCTAssertEqual(marked(diagnostic, in: query), "nmae")
        XCTAssertEqual(diagnostic.severity, .error)
        XCTAssertTrue(diagnostic.message.contains("Did you mean \"name\""), diagnostic.message)
    }

    func testMissingArgumentsWrongValuesAndUnknownEnumValues() {
        XCTAssertEqual(marks("{ node { id } }"), ["node"])
        XCTAssertEqual(marks("{ books(first: \"ten\") { id } }"), ["\"ten\""])
        XCTAssertEqual(marks("{ books(filter: { genre: FANTASY }) { id } }"), ["FANTASY"])
        XCTAssertEqual(marks("{ books(nope: 1) { id } }"), ["nope"])
        XCTAssertEqual(marks("{ book(lookup: { id: \"1\", isbn: \"2\" }) { id } }").count, 1, "@oneOf takes exactly one field")
    }

    func testSelectionsMustMatchWhatTheyAreOn() {
        // As graphql-js does, the selection that should not be there is marked.
        XCTAssertEqual(marks("{ ping { length } }"), ["{"])
        XCTAssertEqual(marks("{ me }"), ["me"])
        XCTAssertEqual(marks("{ me { ... on Book { title } } }"), ["Book"])
    }

    func testVariablesMustBeDeclaredUsedAndOfAnInputType() {
        XCTAssertEqual(marks("query($a: Nope) { books(first: $a) { id } }").first, "Nope")
        XCTAssertEqual(marks("{ books(first: $missing) { id } }"), ["$missing"])
        XCTAssertEqual(marks("query($unused: Int) { ping }"), ["$unused"])
        XCTAssertEqual(marks("query($id: String) { node(id: $id) { id } }"), ["$id"], "a String cannot fill an ID!")
    }

    func testSyntaxErrorsMarkTheTokenAtFaultWithoutGraphQLSwiftsPrefix() throws {
        let colon = try XCTUnwrap(validator.diagnostics(for: "{ me(: 1) { id } }").first)
        let unclosed = try XCTUnwrap(validator.diagnostics(for: "{ me { name }").first)

        XCTAssertEqual(marked(colon, in: "{ me(: 1) { id } }"), ":")
        XCTAssertFalse(colon.message.contains("Syntax Error"), colon.message)
        XCTAssertFalse(colon.message.contains("\n"), colon.message)
        XCTAssertEqual(marked(unclosed, in: "{ me { name }"), "}", "the end of the document marks its last token")
    }

    /// GraphQLSwift counts positions in UTF-8; the marks land right after emoji and accents all the same.
    func testMarksHoldAfterNonASCIIText() {
        XCTAssertEqual(marks("{ search(text: \"📚 café ☕️\") { __typename } me { nmae } }"), ["nmae"])
        XCTAssertEqual(marks("# Ünïcödé 🎉\n{ me(: 1) { id } }"), [":"])
    }

    func testTemplatesAreReadAsWhatTheyStandFor() {
        let fine = [
            "{ node(id: {{id}}) { id } }",
            "{ search(text: \"{{query}} and more\") { __typename } }",
            "{ search(text: \"\"\"{{query}}\"\"\") { __typename } }",
            "{ book(lookup: {{lookup}}) { title } }",
            "{ books(filter: { authorIDs: [{{first}}, {{second}}] }) { id } }",
            "query($n: Int = {{limit}}) { books(first: $n) { id } }",
            "{ me { {{field}} } }",
            "{ me { books({{argument}}: 1) { id } } }"
        ]
        for query in fine {
            XCTAssertEqual(validator.diagnostics(for: query), [], query)
        }
    }

    func testTemplatesDoNotHideProblemsAroundThem() {
        XCTAssertEqual(marks("{ me { nmae } node(id: {{id}}) { id } }"), ["nmae"])
        XCTAssertEqual(marks("{ node(id: {{id}}) { idd } }"), ["idd"])
    }

    func testDeprecatedUseIsAWarning() throws {
        let diagnostics = validator.diagnostics(for: "{ me { nickname } books(legacyPage: 1, filter: { genre: SCIENCE_FICTION }) { id } }")

        XCTAssertEqual(diagnostics.map(\.severity), [.warning, .warning, .warning])
        XCTAssertTrue(diagnostics.first?.message.contains("Use `name`.") == true, "\(diagnostics)")
    }

    func testSeveralOperationsNeedTheOperationFieldToNameOne() {
        let query = "query A { ping } query B { me { id } }"

        XCTAssertEqual(validator.diagnostics(for: query).map(\.severity), [.warning])
        XCTAssertEqual(marks(query), ["query"])
        XCTAssertEqual(validator.diagnostics(for: query, operationName: "B"), [])
        XCTAssertEqual(validator.diagnostics(for: query, operationName: "C").map(\.message), ["No operation here is named “C”."])
        XCTAssertEqual(validator.diagnostics(for: query, operationName: "{{operation}}"), [])
        XCTAssertEqual(validator.diagnostics(for: "query A { ping }", operationName: "Z").count, 1)
    }

    func testWithoutASchemaOnlySyntaxIsChecked() {
        XCTAssertEqual(GraphQLDocumentValidator.syntaxOnly.diagnostics(for: "{ nmae }"), [])
        XCTAssertEqual(GraphQLDocumentValidator.syntaxOnly.diagnostics(for: "{ nmae").count, 1)
        XCTAssertEqual(GraphQLDocumentValidator.syntaxOnly.diagnostics(for: "{ a(id: {{x}}) }"), [])
    }

    func testDocumentsTooDeepToCheckSaySo() {
        let deep = String(repeating: "{ a ", count: 200) + String(repeating: "}", count: 200)

        let diagnostics = validator.diagnostics(for: deep)

        XCTAssertEqual(diagnostics.map(\.severity), [.warning])
        XCTAssertTrue(diagnostics.first?.message.contains("too deep") == true)
    }

    /// GraphQLSwift's own errors would quote it, which takes longer the deeper it nests, up to forever.
    func testALongValueOfTheWrongKindIsNamedNotQuoted() {
        let nested = String(repeating: "[", count: 60) + String(repeating: "]", count: 60)
        for (query, expected) in [
            ("{ node(id: \(nested)) { id } }", "\"ID\", found a list."),
            ("{ books(first: \(nested)) { id } }", "\"Int\", found a list."),
            ("{ books(first: {a: \(nested)}) { id } }", "\"Int\", found an object."),
            ("{ books(filter: \(nested)) { id } }", "\"BookFilter\", found a list."),
            ("{ books(filter: {and: \(nested)}) { id } }", "\"BookFilter\", found a list."),
            ("{ books(filter: {genre: \(nested)}) { id } }", "\"Genre\", found a list."),
            ("{ books(filter: {genre: \"\"\"\(nested)\(nested)\"\"\"}) { id } }", "\"Genre\", found a string."),
            ("{ books(filter: {genre: 1\(String(repeating: "0", count: 200))}) { id } }", "\"Genre\", found a number."),
            ("query($first: Int = \(nested)) { books(first: $first) { id } }", "\"Int\", found a list.")
        ] {
            XCTAssertEqual(validator.diagnostics(for: query).map(\.message), ["Expected value of type \(expected)"], query)
        }
    }

    func testAValueIsQuotedUpToFiveLevelsAnd200Bytes() {
        func messages(genre: String) -> [String] {
            validator.diagnostics(for: "{ books(filter: {genre: \(genre)}) { id } }").map(\.message)
        }

        let text = { (length: Int) in "\"" + String(repeating: "a", count: length - 2) + "\"" }
        for (short, long) in [("[[[[[]]]]]", "[[[[[[]]]]]]"), (text(200), text(201))] {
            XCTAssertEqual(messages(genre: short).map { $0.contains(short) }, [true])
            XCTAssertEqual(messages(genre: long).map { $0.contains("found a ") }, [true])
        }
    }

    func testALongValueOfTheRightKindIsCheckedLikeAnyOther() {
        let filter = "{authorIDs: [\(String(repeating: "1 ", count: 200))], and: [{and: [{and: [{and: [{genre: FANTASY, titleContains: 1}]}]}]}]}"
        let query = "{ books(filter: \(filter)) { id } }"

        XCTAssertEqual(validator.diagnostics(for: query).map { marked($0, in: query) }, ["FANTASY", "1"])
    }

    func testALongValueItsPlaceTakesIsAllowed() async throws {
        let sdl = "scalar JSON type Query { a(json: JSON, ids: [ID!]!, id: ID, text: String): Int }"
        let custom = GraphQLDocumentValidator(typeSystem: try await GraphQLTypeSystem.loading(schemaFile: Data(sdl.utf8)).typeSystem)
        let ids = "[" + String(repeating: "1 ", count: 200) + "]"
        let text = "\"\(String(repeating: "x", count: 201))\""

        for json in ["{k: \(text)}", "[[[[[[1]]]]]]", ids] {
            XCTAssertEqual(custom.diagnostics(for: "{ a(json: \(json), ids: \(ids), id: \(text), text: \(text)) }"), [], json)
        }
        XCTAssertNil(custom.issue)
    }

    func testOnlyAValueForGraphQLsOwnTypesCanBeOfTheWrongKind() async throws {
        let sdl = "scalar BigInt type Query { a(big: BigInt, count: Int): Int }"
        let custom = GraphQLDocumentValidator(typeSystem: try await GraphQLTypeSystem.loading(schemaFile: Data(sdl.utf8)).typeSystem)

        for value in ["123456789012345678901234567890", "1.5", "\"x\"", "ANY", "[1]", "{k: 1}"] {
            let query = "{ a(big: \(value), count: [2]) b: a(count: \"no\") }"
            XCTAssertEqual(custom.diagnostics(for: query).map { marked($0, in: query) }, ["[", "\"no\""], value)
        }
    }

    /// The template's quote closes the string before it is masked, not after.
    func testATemplateCantHideNesting() {
        let query = #"{ node(id: "{{a"b}}" "# + String(repeating: "[", count: 65) + #"") }"#

        XCTAssertEqual(validator.diagnostics(for: query).map(\.severity), [.warning])
    }

    func testANameTooLongToCheckSaysSo() {
        let message = "This document has a name longer than 1000 letters, too long to check."
        for (name, isChecked) in [
            (String(repeating: "n", count: 1000), true),
            (String(repeating: "n", count: 1001), false),
            (String(repeating: "n", count: 997) + "{{b}}", false)
        ] {
            let diagnostics = validator.diagnostics(for: "{ \(name) }")
            XCTAssertEqual(diagnostics.map { $0.message == message }, [!isChecked], "\(name.count)")
            XCTAssertEqual(diagnostics.map(\.severity), [isChecked ? .error : .warning])
            XCTAssertEqual(diagnostics.first?.range, NSRange(location: 2, length: name.count))
        }
        let afterNumber = "{ books(first: -1.5e+5\(String(repeating: "e", count: 1001)): 1) { id } }"
        XCTAssertEqual(validator.diagnostics(for: afterNumber).map(\.message), [message])
    }

    func testABlockStringTooLongToCheckSaysSo() {
        func diagnostics(lines: Int, breaks: String = "\n", end: String = #"""""#) -> [GraphQLDiagnostic] {
            let text = String(repeating: breaks, count: lines - 1)
            return validator.diagnostics(for: #"{ node(id: """"# + text + end + ") { id } }")
        }

        for breaks in ["\n", "\r", "\r\n"] {
            XCTAssertEqual(diagnostics(lines: 2000, breaks: breaks), [])
            let long = diagnostics(lines: 2001, breaks: breaks)
            XCTAssertEqual(long.map(\.message), ["This document has a block string of more than 2000 lines, too long to check."])
            XCTAssertEqual(long.first?.range, NSRange(location: 11, length: 3))
        }
        XCTAssertEqual(diagnostics(lines: 2001, end: "").map(\.severity), [.error], "One that never ends")
    }

    func testFragmentsThatLeadTooDeepSaySo() {
        func chain(_ name: String, _ count: Int, through link: (String) -> String = { $0 }, endingIn end: String = "__typename") -> String {
            (1..<count).map { "fragment \(name)\($0) on Root { " + link("...\(name)\($0 + 1)") + " } " }.joined()
                + "fragment \(name)\(count) on Root { \(end) } "
        }
        let isTooDeep = { (diagnostic: GraphQLDiagnostic) in
            diagnostic.message == "This document's fragments lead too deep into one another to check."
        }

        for link in [{ $0 }, { "me { \($0) }" }, { "... on Root { \($0) }" }] as [(String) -> String] {
            XCTAssertFalse(validator.diagnostics(for: "{ ...F1 } " + chain("F", 100, through: link)).contains(where: isTooDeep), link("…"))

            let query = "{ ...F1 } " + chain("F", 101, through: link)
            let diagnostics = validator.diagnostics(for: query)
            XCTAssertEqual(diagnostics.map(isTooDeep), [true], link("…"))
            XCTAssertEqual(diagnostics.map(\.severity), [.warning])
            XCTAssertEqual(diagnostics.map { marked($0, in: query) }, ["F1"])
        }

        // Many fragments, none of them deep.
        let wide = "{ ...F } fragment F on Root { " + (1...101).map { "...L\($0) " }.joined() + "} "
            + (1...101).map { "fragment L\($0) on Root { ...Missing } " }.joined()
        XCTAssertFalse(validator.diagnostics(for: wide).contains(where: isTooDeep))

        // A cycle, then a chain it leads to.
        for (count, expected) in [(50, false), (51, true)] {
            let query = "{ ...F1 } " + chain("F", 50, endingIn: "...F1 ...G1") + chain("G", count)
            XCTAssertEqual(validator.diagnostics(for: query).map(isTooDeep), [expected])
        }
    }

    /// GraphQLSwift would take the block's lines for operations.
    func testASchemaBlockIsNotExecutable() {
        for block in ["schema { query: Root }", "extend schema { mutation: Root }"] {
            let query = block + " { nmae }"
            let errors = validator.diagnostics(for: query).filter { $0.severity == .error }

            XCTAssertEqual(errors.map { marked($0, in: query) }, [block, "nmae"])
            XCTAssertEqual(errors.first?.message, "The schema definition is not executable.", block)
        }
    }

    /// GraphQLSwift traps on these only sometimes, by where two equal keys land in a dictionary.
    func testARepeatedOperationIsReportedOnce() {
        let named = "query A { nmae # one\n } query A { nmae, }"
        let diagnostics = validator.diagnostics(for: named, operationName: "A")
        XCTAssertEqual(diagnostics.map { marked($0, in: named) }, ["A", "nmae"])
        XCTAssertEqual(diagnostics.first?.message, "There can be only one operation named \"A\".")

        let another = "query A { me { id } } query A { ping } query A { ping }"
        XCTAssertEqual(validator.diagnostics(for: another, operationName: "A").map(\.range), [NSRange(location: 6, length: 1)])

        let anonymous = "{ nmae } query { nmae } { me { id } }"
        let errors = validator.diagnostics(for: anonymous).filter { $0.severity == .error }
        XCTAssertEqual(errors.map { marked($0, in: anonymous) }, ["{", "nmae", "query", "{"])

        let quoted = "{ ... \"on\" Root { nmae } } { ... on Root { nmae } }"
        XCTAssertEqual(validator.diagnostics(for: quoted).filter { marked($0, in: quoted) == "nmae" }.count, 1)

        let two = "{ ping } { ping }"
        XCTAssertEqual(validator.diagnostics(for: two).filter { $0.severity == .error }.map(\.range.location), [0, 9])
    }

    func testOnlyARepeatedOperationsOwnErrorsWait() {
        for (query, count) in [
            ("query A { nmae } query B { nmae }", 2), ("query A { nmae } mutation A { nmae }", 2),
            ("query A { me { id } } query A { me { id } nmae }", 1), ("query A { me { nmae } } query A { me nmae }", 2),
            ("query A { node(id: \"}\") { id } } query A { node(id: \"}\") { nmae } }", 1),
            ("query A($a: Int @include(if: true)) { nmae } query A($a: Int) { nmae }", 1)
        ] {
            let errors = validator.diagnostics(for: query, operationName: "A").filter { marked($0, in: query) == "nmae" }
            XCTAssertEqual(errors.count, count, query)
        }
    }

    /// GraphQLSwift reads four digits after `\u`, whether or not the text has them.
    func testAnEscapeCutOffByTheEndIsASyntaxError() throws {
        for end in ["", "1", "123", "\"", "\")"] {
            let query = #"{ book(id: "\u"# + end

            let diagnostic = try XCTUnwrap(validator.diagnostics(for: query).first, query)

            XCTAssertEqual(diagnostic.severity, .error, query)
        }
    }

    /// GraphQLSwift counts one line too few in a text that starts with a byte order mark and ends in a line break.
    func testAByteOrderMarkBeforeASyntaxErrorAtTheEndStillReadsAsOne() {
        for query in ["\u{FEFF}{ book", "\u{FEFF}{ book\n", "\u{FEFF}{ book(id: \"éééé"] {
            XCTAssertEqual(validator.diagnostics(for: query).map(\.severity), [.error], query)
        }
    }

    /// GraphQLSwift would work out the default of `In.again` from `In`'s fields, and so without end, and compare one an
    /// enum lacks with each of its values.
    func testAServersDefaultsAreNeverReadForChecking() {
        typealias Schema = GraphQLTypeSystem
        func input(_ name: String, _ type: GraphQLTypeRef, _ defaultValue: String) -> Schema.InputValue {
            Schema.InputValue(name: name, type: .nonNull(type), defaultValue: defaultValue)
        }
        func enumeration(_ name: String, _ values: String...) -> Schema.NamedType {
            Schema.NamedType(name: name, kind: .enumeration, enumValues: values.map { .init(name: $0) })
        }
        let keepingTheirType = [
            input("list", .list(.named("In")), "[{}]"), input("genre", .named("Genre"), "\"\\u"), input("limit", .named("Int"), "ten, roughly"),
            input("price", .named("Float"), "{"), input("on", .named("Boolean"), "x"), input("text", .named("String"), "]"),
            input("id", .named("ID"), "[1"), input("date", .named("Date"), "}"), input("short", .named("Short"), "\"\"")
        ]
        let nullable = [
            input("in", .named("In"), "{}"), input("true", .named("True"), "true"), input("false", .named("False"), "false"),
            input("null", .named("Null"), "null"), input("long", .named("Long"), "A"), input("lost", .named("Lost"), "1")
        ]
        let odd = GraphQLDocumentValidator(typeSystem: Schema(rootTypes: [.query: "Query"], types: [
            Schema.NamedType(name: "Query", kind: .object, fields: [
                Schema.Field(name: "a", args: keepingTheirType + nullable, type: .named("Int"))
            ]),
            Schema.NamedType(name: "In", kind: .inputObject, enumValues: [.init(name: "A")], inputFields: [input("again", .named("In"), "{}")]),
            enumeration("Genre", "SCIENCE", "true"), enumeration("True", "true"), enumeration("False", "false"), enumeration("Null", "null"),
            enumeration("Short", String(repeating: "A", count: 100)), enumeration("Long", String(repeating: "A", count: 101)),
            Schema.NamedType(name: "Date", kind: .scalar), Schema.NamedType(name: "Lost", kind: .inputObject)
        ]))

        XCTAssertEqual(odd.diagnostics(for: "{ a }"), [], "each argument still has a default")
        XCTAssertNil(odd.issue)
        XCTAssertEqual(odd.diagnostics(for: "{ a(in: {}) }"), [])
        for (inputs, errors) in [(keepingTheirType, 1), (nullable, 0)] {
            for input in inputs {
                XCTAssertEqual(odd.diagnostics(for: "{ a(\(input.name): null) }").count, errors, input.name)
            }
        }
    }

    /// Printed as SDL, such a name could read as anything.
    func testASchemaWithANameGraphQLDoesntAllowLeavesOnlySyntaxChecked() {
        typealias Schema = GraphQLTypeSystem
        func issue(_ types: Schema.NamedType..., directives: [Schema.Directive] = [], query: String = "Query") -> String? {
            let field = Schema.Field(name: "a", type: .named("Int"))
            let odd = GraphQLDocumentValidator(typeSystem: Schema(
                rootTypes: [.query: query],
                types: [Schema.NamedType(name: "Query", kind: .object, fields: [field])] + types,
                directives: directives
            ))
            XCTAssertEqual(odd.diagnostics(for: "{ nope }").isEmpty, odd.issue != nil)
            return odd.issue
        }
        let bad = "Page<Book>"
        let int = GraphQLTypeRef.named("Int")
        let input = Schema.InputValue(name: "a", type: int)
        let badInputs = [Schema.InputValue(name: bad, type: int), Schema.InputValue(name: "a", type: .list(.named(bad)))]

        var issues = [
            issue(query: bad),
            issue(.init(name: bad, kind: .scalar)),
            issue(.init(name: "A", kind: .object, fields: [.init(name: "a", type: int)], interfaces: [bad])),
            issue(.init(name: "A", kind: .union, possibleTypes: [bad])),
            issue(.init(name: "A", kind: .enumeration, enumValues: [.init(name: bad)])),
            issue(.init(name: "A", kind: .object, fields: [.init(name: bad, type: int)])),
            issue(.init(name: "A", kind: .object, fields: [.init(name: "a", type: .nonNull(.named(bad)))])),
            issue(directives: [.init(name: bad, locations: [.field])])
        ]
        for value in badInputs {
            issues.append(issue(.init(name: "A", kind: .inputObject, inputFields: [value])))
            issues.append(issue(.init(name: "A", kind: .object, fields: [.init(name: "a", args: [value], type: int)])))
            issues.append(issue(directives: [.init(name: "a", locations: [.field], args: [value])]))
        }
        for (index, issue) in issues.enumerated() {
            XCTAssertEqual(issue?.contains("GraphQL doesn't allow the name “\(bad)”"), true, "\(index): \(issue ?? "")")
        }
        XCTAssertEqual(issue(.init(name: "1a", kind: .scalar))?.contains("the name “1a”"), true)
        let marks = "a" + String(repeating: "\u{301}", count: 1_000)
        XCTAssertEqual(issue(.init(name: marks, kind: .scalar))?.contains("the name “\(String(marks.unicodeScalars.prefix(80)))”"), true)
        XCTAssertNil(issue(.init(name: "_A1", kind: .inputObject, inputFields: [input])))
    }

    func testDescriptionsAreLeftOutOfTheSDLForChecking() {
        let described = GraphQLTypeSystem(
            description: "Words",
            rootTypes: [.query: "Query"],
            types: [
                .init(name: "Query", kind: .object, description: "Words", fields: [
                    .init(name: "a", description: "Words", args: [.init(name: "a", description: "Words", type: .named("In"))], type: .named("E"))
                ]),
                .init(name: "In", kind: .inputObject, description: "Words", inputFields: [.init(name: "a", description: "Words", type: .named("E"))]),
                .init(name: "E", kind: .enumeration, description: "Words", enumValues: [.init(name: "A", description: "Words")])
            ],
            directives: [.init(name: "d", description: "Words", locations: [.field])]
        )

        XCTAssertEqual(described.sdl().components(separatedBy: "Words").count, 10)
        XCTAssertFalse(described.sdl(.forChecking).contains("Words"))
    }

    func testASchemaTooDeepToRebuildLeavesOnlySyntaxChecked() {
        func validator(nesting levels: Int) -> GraphQLDocumentValidator {
            let type = (0..<levels).reduce(GraphQLTypeRef.named("Int")) { type, _ in .list(type) }
            let query = GraphQLTypeSystem.NamedType(name: "Query", kind: .object, fields: [GraphQLTypeSystem.Field(name: "id", type: type)])
            return GraphQLDocumentValidator(typeSystem: GraphQLTypeSystem(rootTypes: [.query: "Query"], types: [query]))
        }

        // The type's own braces are the 64th level.
        let deep = validator(nesting: 63)
        XCTAssertEqual(deep.diagnostics(for: "{ nmae }").count, 1)
        XCTAssertNil(deep.issue)

        let tooDeep = validator(nesting: 64)
        XCTAssertEqual(tooDeep.diagnostics(for: "{ nmae }"), [])
        XCTAssertEqual(
            tooDeep.issue,
            "Only syntax is checked: the schema could not be rebuilt for validation (it nests deeper than 64 levels, too deep to check)."
        )
    }

    func testASchemaWithANameTooLongToCheckLeavesOnlySyntaxChecked() {
        for (length, issues) in [(1000, 0), (1001, 1)] {
            let field = GraphQLTypeSystem.Field(name: String(repeating: "n", count: length), type: .named("Int"))
            let query = GraphQLTypeSystem.NamedType(name: "Query", kind: .object, fields: [field])
            let validator = GraphQLDocumentValidator(typeSystem: GraphQLTypeSystem(rootTypes: [.query: "Query"], types: [query]))

            XCTAssertEqual(validator.diagnostics(for: "{ nmae }").count, 1 - issues)
            XCTAssertEqual(validator.issue?.contains("a name longer than 1000 letters") ?? false, issues == 1)
        }
    }

    /// The conservative introspection query cannot tell whether a directive repeats; validation must not guess no.
    func testADirectiveOfUnknownRepeatabilityMayRepeat() async throws {
        let conservative = try await GraphQLOracle.decoded(capabilities: .conservative).typeSystem
        let query = "{ me @tag(name: \"a\") @tag(name: \"b\") { id } }"

        XCTAssertEqual(GraphQLDocumentValidator(typeSystem: conservative).diagnostics(for: query), [])
        XCTAssertEqual(validator.diagnostics(for: query), [])
        XCTAssertEqual(validator.diagnostics(for: "{ me @include(if: true) @include(if: false) { id } }").count, 1)
    }

    func testEveryMarkFitsInsideTheDocument() {
        for query in GraphQLAnalysisOracleTests.corpus {
            for cut in stride(from: 1, to: query.utf16.count, by: 7) {
                let text = String(query.utf16.prefix(cut)) ?? ""
                for diagnostic in validator.diagnostics(for: text) {
                    XCTAssertGreaterThan(diagnostic.range.length, 0, text)
                    XCTAssertLessThanOrEqual(NSMaxRange(diagnostic.range), text.utf16.count, text)
                }
            }
        }
    }

    // MARK: - Support

    private func marks(_ query: String) -> [String] {
        validator.diagnostics(for: query).map { marked($0, in: query) }
    }

    private func marked(_ diagnostic: GraphQLDiagnostic, in query: String) -> String {
        (query as NSString).substring(with: diagnostic.range)
    }
}
