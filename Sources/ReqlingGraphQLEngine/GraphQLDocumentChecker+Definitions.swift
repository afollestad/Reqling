@_implementationOnly import GraphQL

extension GraphQLDocumentChecker {
    /// `document` without the definitions that make GraphQLSwift's validation trap, and the errors its rules have for
    /// those: a `schema` block, whose lines it takes for operations.
    static func withoutTraps(_ document: Document) -> (document: Document, errors: [GraphQLError]) {
        var errors: [GraphQLError] = []
        let definitions = document.definitions.filter { definition in
            if definition is SchemaDefinition || definition is SchemaExtensionDefinition {
                errors.append(GraphQLError(message: "The schema definition is not executable.", nodes: [definition]))
                return false
            }
            return true
        }
        return (document.set(value: .array(definitions), key: "definitions"), errors)
    }
}
