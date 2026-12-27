import Foundation

/// What a document or schema can't have more of when it goes to GraphQLSwift.
enum GraphQLLimit {
    /// Its parser recurses with no limit.
    case depth
    /// "Did you mean" compares two names in a table as long as one and as wide as the other.
    case nameLength
    /// Its lexer puts each line of a block string at the front of an array.
    case blockStringLines
    /// Building a schema takes quadratic time in its types, and in the extensions of one.
    case definitions

    static let maxDepth = 64
    static let maxNameLength = 1000
    static let maxBlockStringLines = 2000
    /// An extension counts twice, by both its keywords.
    static let maxDefinitions = 10_000
    private static let definitionKeywords: Set = ["scalar", "type", "interface", "union", "enum", "input", "directive", "extend"]

    /// The first of `tokens` past a limit, and which.
    static func exceeded(by tokens: [GraphQLToken]) -> (limit: GraphQLLimit, token: GraphQLToken)? {
        var depth = 0
        var definitions = 0
        for token in tokens {
            if token.kind == .name, token.range.length > maxNameLength {
                return (.nameLength, token)
            }
            // One that never ends is a syntax error, and costs nothing.
            if case .blockString(terminated: true, let lines) = token.kind, lines > maxBlockStringLines {
                return (.blockStringLines, token)
            }
            if depth == 0, token.kind == .name, definitionKeywords.contains(token.text) {
                definitions += 1
                if definitions > maxDefinitions {
                    return (.definitions, token)
                }
            }
            guard token.kind == .punctuator else {
                continue
            }
            if ["{", "(", "["].contains(token.text) {
                depth += 1
            } else if ["}", ")", "]"].contains(token.text) {
                depth = max(0, depth - 1)
            }
            if depth > maxDepth {
                return (.depth, token)
            }
        }
        return nil
    }

    /// Follows what is past the limit, and comes before what can't be done with it: "to check".
    var problem: String {
        switch self {
        case .depth: "nests deeper than \(Self.maxDepth) levels, too deep"
        case .nameLength: "has a name longer than \(Self.maxNameLength) letters, too long"
        case .blockStringLines: "has a block string of more than \(Self.maxBlockStringLines) lines, too long"
        case .definitions: "has more than \(Self.maxDefinitions) types and extensions, too many"
        }
    }
}
