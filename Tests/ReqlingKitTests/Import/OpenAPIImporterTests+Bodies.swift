import Foundation
@testable import ReqlingKit
import XCTest

/// Parameters as rows and example bodies, from examples or made from schemas.
extension OpenAPIImporterTests {
    func testParametersBecomeRowsOnWhenRequired() async throws {
        let list = try spec(try await petstore(), "pets", "List pets")

        XCTAssertEqual(list.queryParameters.map { "\($0.key)=\($0.value) \($0.isEnabled)" }, ["limit=20 false", "tags=dog false", "tags=🐱 false"])
        XCTAssertEqual(list.headers.map { "\($0.key)=\($0.value) \($0.isEnabled)" }, ["X-Trace=3fa85f64-5717-4562-b3fc-2c963f66afa6 true"],
                       "Accept is left to the response")
    }

    func testAPathVariableTakesOnlyAValueTheDocumentGives() async throws {
        let plan = try await plan("""
        openapi: 3.1.0
        info: {title: Paths, version: '1'}
        paths:
          /orgs/{org}/teams/{team}:
            get:
              summary: Team
              parameters:
                - {name: org, in: path, required: true, schema: {type: string}}
                - {name: team, in: path, required: true, schema: {type: string, default: core}}
              responses: {}
        """)

        let values = try spec(plan, "Team").pathVariables.map { "\($0.key)=\($0.value)" }

        XCTAssertEqual(values, ["org=", "team=core"], "Left empty, Send asks for it rather than sending a made-up “string”")
    }

    func testAJSONBodyIsMadeFromItsSchemaAcrossFiles() async throws {
        let plan = try await petstore()
        let add = try spec(plan, "pets", "Add a pet")

        XCTAssertEqual(add.body.mode, .raw)
        XCTAssertEqual(add.body.raw.contentType, "application/json", "JSON over XML")
        XCTAssertEqual(add.body.raw.text, """
        {
          "name": "Rex",
          "status": "available",
          "emoji": "🐶",
          "category": {
            "name": "string"
          },
          "owner": {
            "name": "Ada",
            "pets": []
          }
        }
        """, "readOnly id left out; the recursive category and the pets loop stop")
        let order = try spec(plan, "store", "Place an order")
        XCTAssertEqual(order.body.mode, .urlEncoded)
        XCTAssertEqual(order.body.urlEncoded.map { "\($0.key)=\($0.value) \($0.isEnabled)" }, ["petId=0 true", "note=string false"])
    }

    /// `Node` is a part of itself, directly and through `Base`, which it also names twice.
    func testAFormReadsASchemaThatIsPartOfItselfOnce() async throws {
        let plan = try await plan(Self.body("multipart/form-data", schema: "$ref: '#/components/schemas/Node'", schemas: """
        Node:
          allOf:
            - $ref: '#/components/schemas/Node'
            - $ref: '#/components/schemas/Base'
            - $ref: '#/components/schemas/Base'
            - {type: object, required: [kind], properties: {photo: {type: string}, size: {type: integer}}}
          required: [name]
          properties: {name: {type: string}}
        Base:
          allOf: [{$ref: '#/components/schemas/Node'}]
          properties: {kind: {type: string}, photo: {type: string, format: binary}}
        """))

        let fields = try spec(plan, "Body").body.formData.map { "\($0.key) \($0.kind) \($0.isEnabled)" }
        XCTAssertEqual(fields, ["kind text true", "photo file false", "size text false", "name text true"], "The first part's photo counts")
    }

    private func formFields(_ document: String) async throws -> [String] {
        try spec(try await plan(document), "Body").body.formData.map { "\($0.key) \($0.kind) \($0.isEnabled)" }
    }

    /// Directly, and beside a reference on the way.
    func testAFormReadsWhatIsBesideItsReferenceWhereThatCombines() async throws {
        let document = Self.body("multipart/form-data", schema: """
        $ref: '#/components/schemas/Named'
        required: [photo]
        properties: {photo: {type: string, format: binary}}
        """, schemas: """
        Named:
          $ref: '#/components/schemas/Base'
          required: [name]
          properties: {name: {type: string}}
        Base: {type: object, properties: {size: {type: integer}}}
        """)
        let combined = try await formFields(document)
        XCTAssertEqual(combined, ["size text false", "name text true", "photo file true"])
        let older = try await formFields(document.replacingOccurrences(of: "openapi: 3.1.0", with: "openapi: 3.0.3"))
        XCTAssertEqual(older, ["size text true"], "3.0 ignores what's beside a reference")
    }

    func testWhatIsBesideAReferenceInAnotherFileIsReadThere() async throws {
        let directory = try TemporaryDirectory()
        defer { directory.remove() }
        let root = directory.file("openapi.yaml")
        try Data(Self.body("multipart/form-data", schema: "$ref: 'pets.yaml#/Named'").utf8).write(to: root)
        try Data("""
        Named: {$ref: '#/Base', allOf: [{$ref: '#/Photo'}]}
        Base: {type: object, properties: {name: {type: string}}}
        Photo: {type: object, properties: {photo: {type: string, format: binary}}}
        """.utf8).write(to: directory.file("pets.yaml"))

        let plan = OpenAPIImporter.plan(try await OpenAPILoaderTests.load(root))

        XCTAssertEqual(try spec(plan, "Body").body.formData.map { "\($0.key) \($0.kind)" }, ["name text", "photo file"])
    }

    /// `Pet` is already part of `Dog`.
    func testAFormReadsWhatIsBesideASecondReferenceToASchema() async throws {
        let document = Self.body("multipart/form-data", schema: """
        allOf:
          - $ref: '#/components/schemas/Dog'
          - $ref: '#/components/schemas/Pet'
            required: [bark, photo]
            allOf: [{properties: {photo: {type: string, format: binary}}}]
        """, schemas: """
        Pet: {type: object, required: [name], properties: {name: {type: string}}}
        Dog: {allOf: [{$ref: '#/components/schemas/Pet'}], properties: {bark: {type: string}}}
        """)

        let combined = try await formFields(document)
        XCTAssertEqual(combined, ["name text true", "bark text true", "photo file true"])
        let older = try await formFields(document.replacingOccurrences(of: "openapi: 3.1.0", with: "openapi: 3.0.3"))
        XCTAssertEqual(older, ["name text true", "bark text false"])
    }

    private static let choiceSchemas = """
    Dog: {type: object, required: [barks], properties: {barks: {type: boolean}, photo: {type: string, format: binary}}}
    Cat: {type: object, properties: {lives: {type: integer}}}
    Expression: {type: object, oneOf: [{$ref: '#/components/schemas/Not'}]}
    Not: {type: object, properties: {operands: {type: array, items: {$ref: '#/components/schemas/Expression'}}}}
    Email: {required: [address]}
    Filter: {properties: {type: {type: string}}, discriminator: {propertyName: type}, oneOf: [{$ref: '#/components/schemas/And'}]}
    And: {properties: {filters: {type: array, items: {$ref: '#/components/schemas/Filter'}}}}
    Pet: {properties: {kind: {type: string}}, discriminator: {propertyName: kind}, oneOf: [{$ref: '#/components/schemas/Hamster'}]}
    Hamster: {allOf: [{$ref: '#/components/schemas/Pet'}, {properties: {friends: {type: array, items: {$ref: '#/components/schemas/Pet'}}}}]}
    Group: {type: object, properties: {op: {type: string}, rules: {type: array, items: {$ref: '#/components/schemas/Rule'}}}}
    Rule: {type: object, properties: {id: {type: string}}, oneOf: [{$ref: '#/components/schemas/AnyGroup'}]}
    AnyGroup: {anyOf: [{$ref: '#/components/schemas/Group'}, {$ref: '#/components/schemas/Cat'}]}
    Owner: {properties: {pets: {type: array, items: {properties: {id: {type: string}}, oneOf: [{$ref: '#/components/schemas/Owned'}]}}}}
    Owned: {properties: {owner: {$ref: '#/components/schemas/Owner'}}, anyOf: [{required: [id]}]}
    """

    func testAChoiceAddsToWhatItsSchemaSays() async throws {
        for (schema, expected) in [
            ("{properties: {a: {type: string}, b: {type: string}}, anyOf: [{required: [a]}, {required: [b]}]}", #"{"a":"string","b":"string"}"#),
            (
                "{properties: {kind: {type: string}, id: {type: integer}}, discriminator: {propertyName: kind}, "
                    + "oneOf: [{$ref: '#/components/schemas/Dog'}, {$ref: '#/components/schemas/Cat'}]}",
                #"{"kind":"Dog","id":0,"barks":true,"photo":""}"#
            ),
            (
                "{properties: {kind: {type: string}, address: {type: string}}, oneOf: [{$ref: '#/components/schemas/Email'}], "
                    + "discriminator: {propertyName: kind, mapping: {email: '#/components/schemas/Email'}}}",
                #"{"kind":"email","address":"string"}"#
            ),
            ("{oneOf: [{$ref: '#/components/schemas/Cat'}], anyOf: [{properties: {a: {type: string}}}]}", #"{"a":"string","lives":0}"#),
            ("{type: string, anyOf: [{enum: [small]}, {enum: [large]}]}", #""small""#),
            ("{oneOf: [{type: 'null'}, {$ref: '#/components/schemas/Cat'}]}", #"{"lives":0}"#),
            ("{additionalProperties: true, oneOf: [{$ref: '#/components/schemas/Cat'}]}", #"{"lives":0}"#),
            ("{additionalProperties: true, anyOf: [{required: [a]}]}", #"{"additionalProp1":{}}"#),
            ("{$ref: '#/components/schemas/Not'}", #"{"operands":[]}"#),
            ("{$ref: '#/components/schemas/And'}", #"{"filters":[]}"#),
            ("{$ref: '#/components/schemas/Hamster'}", #"{"kind":"Hamster","friends":[]}"#),
            ("{$ref: '#/components/schemas/Group'}", #"{"op":"string","rules":[]}"#),
            ("{$ref: '#/components/schemas/Owner'}", #"{"pets":[{"id":"string"}]}"#)
        ] {
            let plan = try await plan(Self.body("application/json", schema: schema, schemas: Self.choiceSchemas))
            let text = try spec(plan, "Body").body.raw.text
            XCTAssertEqual(text.filter { !$0.isWhitespace }, expected)
        }

        let form = try await plan(Self.body("multipart/form-data", schema: """
        required: [name]
        properties: {name: {type: string}, note: {type: string}}
        oneOf: [{$ref: '#/components/schemas/Dog'}, {$ref: '#/components/schemas/Cat'}]
        """, schemas: Self.choiceSchemas))
        XCTAssertEqual(
            try spec(form, "Body").body.formData.map { "\($0.key) \($0.kind) \($0.isEnabled)" },
            ["name text true", "note text false", "barks text true", "photo file false"]
        )
    }

    func testAFormSendsThePropertyThatNamesItsChoice() async throws {
        let schema = "oneOf: [{$ref: '#/components/schemas/Dog'}]\ndiscriminator: {propertyName: kind, mapping: {dog: '#/components/schemas/Dog'}}"
        for (required, expected) in [
            ("required: [barks], ", ["kind text true", "barks text true", "note text false"]),
            ("", ["kind text true", "barks text true", "note text true"])
        ] {
            let fields = try await formFields(Self.body("multipart/form-data", schema: schema, schemas: """
            Dog: {type: object, \(required)properties: {kind: {const: dog}, barks: {type: string}, note: {type: string}}}
            """))
            XCTAssertEqual(fields, expected)
        }
    }

    func testAGivenExampleIsntJudgedByAChoiceItMayNotShow() async throws {
        let choices = """
        oneOf:
          - {required: [grant, code], properties: {grant: {type: string}, code: {type: string}}}
          - {required: [grant, token], properties: {grant: {type: string}, token: {type: string}}}
        """
        let example = "example: {grant: refresh, token: abc}"
        for schema in ["\(choices)\n\(example)", "\(example)\nallOf:\n  - \(choices.replacingOccurrences(of: "\n", with: "\n    "))"] {
            let fields = try await formFields(Self.body("multipart/form-data", schema: schema))
            XCTAssertEqual(fields, ["grant text true", "token text true"])
        }
        let named = Self.body("multipart/form-data", schema: "$ref: '#/components/schemas/Grant'\n\(example)", schemas: """
        Grant:
          \(choices.replacingOccurrences(of: "\n", with: "\n  "))
        """)
        let besideReference = try await formFields(named)
        XCTAssertTrue(besideReference.contains("token text true"), "\(besideReference)")
        func beside(_ media: String) -> String {
            Self.body(media, schema: choices).replacingOccurrences(of: "\(media):\n", with: "\(media):\n            \(example)\n")
        }
        let fields = try await formFields(beside("multipart/form-data"))
        XCTAssertEqual(fields, ["grant text true", "token text true"])
        let urlEncoded = try spec(try await plan(beside("application/x-www-form-urlencoded")), "Body").body.urlEncoded
        XCTAssertEqual(urlEncoded.map { "\($0.key) \($0.isEnabled)" }, ["grant true", "token true"])
    }

    func testAGivenExamplesFileIsLeftToChoose() async throws {
        let document = Self.body("multipart/form-data", schema: """
        oneOf: [{required: [photo], properties: {photo: {type: string, format: binary}}}, {properties: {url: {type: string}}}]
        """)
        let example = "multipart/form-data:\n            example: {name: Rex, photo: rex.png}\n"

        let fields = try await formFields(document.replacingOccurrences(of: "multipart/form-data:\n", with: example))

        XCTAssertEqual(fields, ["name text true", "photo file true"])
    }

    func testAFormDescribedByItsItemsHasTheirFields() async throws {
        let document = Self.body("multipart/mixed", schema: "properties: {name: {type: string}, note: {type: string}}")

        let fields = try await formFields(document.replacingOccurrences(of: " schema:", with: " itemSchema:"))

        XCTAssertEqual(fields, ["name text true", "note text true"])
    }

    func testAnIntegersExampleIsOnePastItsExclusiveMinimum() async throws {
        let plan = try await plan(Self.body(schema: """
        type: object
        properties:
          past: {type: integer, exclusiveMinimum: 4}
          largest: {type: integer, exclusiveMinimum: 9223372036854775807}
        """))

        XCTAssertEqual(try spec(plan, "Body").body.raw.text, """
        {
          "past": 5,
          "largest": 9223372036854775807
        }
        """, "The largest integer has none past it")
    }

    func testOtherMediaTypesAndExamples() async throws {
        let plan = try await plan(Self.mediaDocument)
        let upload = try spec(plan, "Upload")
        let raw = try spec(plan, "Raw")

        let parts = upload.body.formData.map { "\($0.key) \($0.kind) \($0.value) \($0.contentType ?? "-")" }
        XCTAssertEqual(parts, ["title text Cat -", "photo file  image/png"])
        XCTAssertEqual(raw.body.mode, .binary)
        XCTAssertEqual(raw.body.binary.contentType, "application/octet-stream")
        XCTAssertEqual(try spec(plan, "Config").body.raw.text, "name: app\nenabled: true\ntags:\n- a\n- b\n")
        XCTAssertEqual(try spec(plan, "Choice").body.raw.text, "{\n  \"kind\": \"dog\",\n  \"barks\": true\n}")
        XCTAssertEqual(messages(plan, .node(["Upload"])), ["Choose the file for “photo”."])
        XCTAssertEqual(messages(plan, .node(["Raw"])), ["Choose its body's file (application/octet-stream)."])
    }

    /// A document whose one operation, “Body”, sends `schema` as `media`; `schemas` is its `components.schemas`.
    static func body(_ media: String = "application/json", schema: String, schemas: String = "{}") -> String {
        func indented(_ text: String, by spaces: Int) -> String {
            text.split(separator: "\n").map { String(repeating: " ", count: spaces) + $0 }.joined(separator: "\n")
        }
        return """
        openapi: 3.1.0
        info: {title: Body, version: '1'}
        paths:
          /body:
            post:
              summary: Body
              requestBody:
                content:
                  \(media):
                    schema:
        \(indented(schema, by: 14))
              responses: {}
        components:
          schemas:
        \(indented(schemas, by: 4))
        """
    }

    private static let mediaDocument = """
    openapi: 3.1.0
    info: {title: Media, version: '1'}
    paths:
      /upload:
        post:
          summary: Upload
          requestBody:
            content:
              multipart/form-data:
                schema:
                  type: object
                  properties:
                    title: {type: string, example: Cat}
                    photo: {type: string, format: binary}
                encoding:
                  photo: {contentType: image/png}
          responses: {}
      /raw:
        put:
          summary: Raw
          requestBody:
            content:
              application/octet-stream: {}
          responses: {}
      /config:
        post:
          summary: Config
          requestBody:
            content:
              application/yaml:
                examples:
                  first: {value: {name: app, enabled: true, tags: [a, b]}}
          responses: {}
      /choice:
        post:
          summary: Choice
          requestBody:
            content:
              application/json:
                schema:
                  oneOf: [{$ref: '#/components/schemas/Dog'}, {$ref: '#/components/schemas/Cat'}]
                  discriminator: {propertyName: kind, mapping: {dog: '#/components/schemas/Dog'}}
          responses: {}
    components:
      schemas:
        Dog: {type: object, properties: {kind: {type: string}, barks: {type: boolean}}}
        Cat: {type: object, properties: {kind: {type: string}}}
    """
}
