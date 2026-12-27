@_implementationOnly import GraphQL

extension GraphQLDocumentChecker {
    /// `document` without the definitions that GraphQLSwift's validation can't take, and the errors its rules have for
    /// those: a schema's, all of which it reports in one step, trapping on a `schema` block, whose lines it takes for
    /// operations; and an operation that repeats an earlier one, since it keeps facts about each in a dictionary where equal
    /// keys have different hashes. Those found once `timer` is up have no errors.
    static func executable(_ document: Document, timer: GraphQLCheckTimer) -> (document: Document, errors: [GraphQLError]) {
        var errors: [GraphQLError] = []
        func report(_ message: String, _ nodes: [any Node]) {
            if !timer.check() {
                errors.append(GraphQLError(message: message, nodes: nodes))
            }
        }
        var operations: [[String]: OperationDefinition] = [:]
        var names: [String: Name] = [:]
        let definitions = document.definitions.filter { definition in
            if definition is TypeSystemDefinition {
                let type = definition as? TypeDefinition ?? (definition as? TypeExtensionDefinition)?.definition
                report("The \(type.map { "\"\($0.name.value)\"" } ?? "schema") definition is not executable.", [definition])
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
                report("There can be only one operation named \"\(name.value)\".", [firstName, name])
            } else {
                let message = "This anonymous operation must be the only defined operation."
                report(message, [first])
                report(message, [operation])
            }
            return false
        }
        return (document.set(value: .array(definitions), key: "definitions"), errors)
    }

    /// The same for any two operations GraphQLSwift finds equal, which ignores the directives of variables and takes
    /// `"on"` for `on`. Ones that differ only in the operation's own variables or directives, or in a value's kind (`1` and
    /// `"1"`), share a key too: no valid document holds both, and the second's own errors wait until it is gone.
    private static func key(of operation: OperationDefinition) -> [String] {
        let set = operation.selectionSet
        return [operation.operation.rawValue, operation.name?.value ?? ""]
            + tokens(from: set.loc?.startToken, toEndOf: set).filter { $0.kind != .comment }.map { $0.value ?? $0.kind.rawValue }
    }

    /// From `first`, before or at the start of `selectionSet`, to the brace that closes it: GraphQLSwift works out where a
    /// node ends before it reads the node.
    static func tokens(from first: Token?, toEndOf selectionSet: SelectionSet) -> [Token] {
        guard let start = selectionSet.loc?.start else {
            return []
        }
        var tokens: [Token] = []
        var token = first
        var depth = 0
        while let current = token {
            tokens.append(current)
            token = current.next
            guard current.start >= start else {
                continue
            }
            depth += current.kind == .openingBrace ? 1 : current.kind == .closingBrace ? -1 : 0
            if depth == 0 {
                break
            }
        }
        return tokens
    }
}
