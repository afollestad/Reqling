import Foundation
@_implementationOnly import GraphQL

/// GraphQLSwift, the Swift port of graphql-js, behind plain Foundation types: building schemas from SDL, and later
/// parsing and validating documents. ReqlingKit wraps it in its own types.
///
/// It is a module of its own, importing `GraphQL` implementation-only, because GraphQLSwift's declarations change how
/// unrelated code type-checks in any module that can see them: in ReqlingKit, `[Int?].compactMap { $0.map(String.init) }`
/// stopped compiling. A plain or `internal import` still lets clients load the module transitively;
/// `@_implementationOnly` does not, and `CheckImplementationOnly` (`Package.swift`) verifies nothing public needs it.
public enum GraphQLEngine {
    /// Introspects an SDL schema with the query `introspectionQuery` names, so a schema file decodes through the same
    /// path as a server's response. Returns the response JSON and anything worth noting about the schema.
    ///
    /// A schema with problems that SDL validation catches (an undefined directive, say) is still read, with an issue.
    /// It runs the query through `execute`, not `graphql()`: the latter refuses any schema that fails `validateSchema`,
    /// such as one without a query type, which the caller can then report more clearly.
    public static func introspection(
        ofSDL sdl: String,
        query introspectionQuery: String
    ) async throws(GraphQLEngineError) -> (json: Data, issues: [String]) {
        var issues: [String] = []
        let plain: (sdl: String, defaults: [[String]: Default])
        do {
            plain = try withoutDefaults(sdl)
        } catch {
            throw GraphQLEngineError("The schema could not be read: \(describe(error, in: sdl))")
        }
        let schema: GraphQLSchema
        do {
            schema = try buildSchema(source: source(plain.sdl))
        } catch {
            do {
                schema = try buildSchema(source: source(plain.sdl), assumeValid: true, assumeValidSDL: true)
                issues.append("The schema has problems, so some checks may be off: \(describe(error, in: sdl))")
            } catch {
                throw GraphQLEngineError("The schema could not be read: \(describe(error, in: sdl))")
            }
        }
        guard schema.queryType != nil else {
            throw GraphQLEngineError("The schema has no query type: define `type Query`, or name one in a `schema { query: … }` block.")
        }
        let result: GraphQLResult
        do {
            let document = try parse(source: Source(body: introspectionQuery))
            result = try await execute(schema: schema, documentAST: document, rootValue: (), context: ())
        } catch {
            throw GraphQLEngineError("The schema could not be introspected: \(describe(error, in: introspectionQuery))")
        }
        issues += result.errors.map { "Introspection reported: \(cleanMessage($0.message))" }
        do {
            return (restoring(plain.defaults, in: try GraphQLJSONEncoder().encode(result)), issues)
        } catch {
            throw GraphQLEngineError("The schema could not be introspected: \(error.localizedDescription)")
        }
    }

    /// `text` for GraphQLSwift to read, with spaces after it: its lexer takes the four bytes after a `\u` without
    /// checking that the text has them, and traps when it doesn't. They can't be line breaks, since its syntax errors
    /// trap on one that ends a text whose first character is a byte order mark. Those errors can point past the end of
    /// `text`, which `line(atUTF8Offset:in:)` and `utf16Offset(ofUTF8Offset:in:)` allow for.
    static func source(_ text: String) -> Source {
        Source(body: text + "    ")
    }
}

/// A failure, in a sentence fit to show.
public struct GraphQLEngineError: Error, Hashable, Sendable {
    public let message: String

    public init(_ message: String) {
        self.message = message
    }
}
