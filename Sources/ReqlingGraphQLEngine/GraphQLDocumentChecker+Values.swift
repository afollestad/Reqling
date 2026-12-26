@_implementationOnly import GraphQL

extension GraphQLDocumentChecker {
    /// GraphQLSwift's rules, kept from any long value of a kind its place never takes. Their errors quote it whole, and
    /// GraphQLSwift prints a long list or object twice, so what is inside is printed twice as often at each level around
    /// it; one given for an enum is then compared with each of the enum's values, letter by letter. A string, number or name
    /// given for GraphQL's own scalars is left to them, since it's printed once.
    static let rules = specifiedRules.map(skippingMisplacedValues) + [misplacedValueRule]

    private static func skippingMisplacedValues(
        _ rule: @escaping @Sendable (ValidationContext) -> Visitor
    ) -> @Sendable (ValidationContext) -> Visitor {
        { context in
            let visitor = rule(context)
            return Visitor(
                enter: { node, key, parent, path, ancestors in
                    guard misplacedValue(node, in: context) == nil else {
                        return .skip
                    }
                    return visitor.enter(node: node, key: key, parent: parent, path: path, ancestors: ancestors)
                },
                leave: { node, key, parent, path, ancestors in
                    visitor.leave(node: node, key: key, parent: parent, path: path, ancestors: ancestors)
                }
            )
        }
    }

    @Sendable private static func misplacedValueRule(_ context: ValidationContext) -> Visitor {
        Visitor(enter: { node, _, _, _, _ in
            guard let message = misplacedValue(node, in: context) else {
                return .continue
            }
            context.report(error: GraphQLError(message: message, nodes: [node]))
            return .skip
        })
    }

    /// The error for `node`, when `rules` are kept from it. Only its text, as each rule asks, and
    /// making a `GraphQLError` counts the document's lines.
    private static func misplacedValue(_ node: any Node, in context: ValidationContext) -> String? {
        let found: String
        switch node.kind {
        case .listValue: found = "a list"
        case .objectValue: found = "an object"
        case .stringValue: found = "a string"
        case .intValue, .floatValue: found = "a number"
        default: return nil
        }
        guard isLong(node), let type = context.inputType, let named = getNamedType(type: type) else {
            return nil
        }
        // Any other scalar is the schema's own, which can take any kind.
        let isScalar = named is GraphQLScalarType
        guard !isScalar || ["Int", "Float", "String", "Boolean", "ID"].contains(named.name) else {
            return nil
        }
        let isTaken = switch node.kind {
        case .listValue:
            // Entering a list makes its items' type the current one.
            ((context.parentInputType as? GraphQLNonNull)?.ofType ?? context.parentInputType) is GraphQLList
        case .objectValue:
            named is GraphQLInputObjectType
        default:
            isScalar
        }
        return isTaken ? nil : "Expected value of type \"\(type)\", found \(found)."
    }

    /// Whether `value` takes over 200 bytes or five levels, so that printing it stays quick however it nests.
    private static func isLong(_ value: any Node) -> Bool {
        var token = value.loc?.startToken
        var length = 0
        var depth = 0
        repeat {
            guard let current = token else {
                return false
            }
            length += current.end - current.start
            depth += [.openingBrace, .openingBracket].contains(current.kind) ? 1 : 0
            depth -= [.closingBrace, .closingBracket].contains(current.kind) ? 1 : 0
            guard length <= 200, depth <= 5 else {
                return true
            }
            token = current.next
        } while depth > 0
        return false
    }
}
