@_implementationOnly import GraphQL

extension GraphQLDocumentChecker {
    /// `document` without the definitions that make GraphQLSwift's validation trap, and the errors its rules have for
    /// those: a `schema` block, whose lines it takes for operations, and an operation that repeats an earlier one, since
    /// it keeps facts about each in a dictionary where equal keys have different hashes.
    static func withoutTraps(_ document: Document) -> (document: Document, errors: [GraphQLError]) {
        var errors: [GraphQLError] = []
        var operations: [[String]: OperationDefinition] = [:]
        var names: [String: Name] = [:]
        let definitions = document.definitions.filter { definition in
            if definition is SchemaDefinition || definition is SchemaExtensionDefinition {
                errors.append(GraphQLError(message: "The schema definition is not executable.", nodes: [definition]))
                return false
            }
            guard let operation = definition as? OperationDefinition else {
                return true
            }
            if let name = operation.name, names[name.value] == nil {
                names[name.value] = name
            }
            let key = self.key(of: operation)
            guard let first = operations[key] else {
                operations[key] = operation
                return true
            }
            if let name = operation.name, let firstName = names[name.value] {
                errors.append(GraphQLError(message: "There can be only one operation named \"\(name.value)\".", nodes: [firstName, name]))
            } else {
                let message = "This anonymous operation must be the only defined operation."
                errors += [first, operation].map { GraphQLError(message: message, nodes: [$0]) }
            }
            return false
        }
        return (document.set(value: .array(definitions), key: "definitions"), errors)
    }

    /// The same for any two operations GraphQLSwift finds equal, which ignores the directives of variables and takes
    /// `"on"` for `on`. Ones that differ only in the operation's own variables or directives, or in a value's kind (`1` and
    /// `"1"`), share a key too: no valid document holds both, and the second's own errors wait until it is gone.
    private static func key(of operation: OperationDefinition) -> [String] {
        var key = [operation.operation.rawValue, operation.name?.value ?? ""]
        var token = operation.selectionSet.loc?.startToken
        var depth = 0
        // Up to the brace that closes the set: GraphQLSwift works out a set's `endToken` before it reads the set.
        repeat {
            guard let current = token else {
                break
            }
            if current.kind != .comment {
                key.append(current.value ?? current.kind.rawValue)
            }
            depth += current.kind == .openingBrace ? 1 : current.kind == .closingBrace ? -1 : 0
            token = current.next
        } while depth > 0
        return key
    }
}
