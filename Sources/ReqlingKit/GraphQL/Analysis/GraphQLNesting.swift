import Foundation

/// Nesting GraphQLSwift can't take: its parser recurses with no limit.
enum GraphQLNesting {
    static let depthLimit = 64

    /// The first of `tokens` nested deeper than `depthLimit`.
    static func tooDeep(in tokens: [GraphQLToken]) -> GraphQLToken? {
        var depth = 0
        return tokens.first { token in
            guard token.kind == .punctuator else {
                return false
            }
            if ["{", "(", "["].contains(token.text) {
                depth += 1
            } else if ["}", ")", "]"].contains(token.text) {
                depth = max(0, depth - 1)
            }
            return depth > depthLimit
        }
    }
}
