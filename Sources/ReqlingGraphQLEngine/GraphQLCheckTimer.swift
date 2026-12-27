import Foundation
@_implementationOnly import GraphQL
import Synchronization

/// Ends a check that takes too long, or whose task was cancelled, keeping the problems found so far. GraphQLSwift looks
/// for line breaks in the whole document for each node an error names, compares each unknown name with every one the
/// schema has, and works out all of an input type's fields again at each one a document gives.
final class GraphQLCheckTimer: Sendable {
    /// The running check's, for `limitInputFields(of:)`: checks may share a schema.
    @TaskLocal private static var current: GraphQLCheckTimer?

    private let isOutOfTime: @Sendable () -> Bool
    private let hasEnded = Atomic(false)

    init(isOutOfTime: @escaping @Sendable () -> Bool) {
        self.isOutOfTime = isOutOfTime
    }

    /// Three seconds of the thread's own processor time, so a busy Mac checks as much as an idle one.
    static func processorTime() -> @Sendable () -> Bool {
        let end = clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) + 3_000_000_000
        return { clock_gettime_nsec_np(CLOCK_THREAD_CPUTIME_ID) > end }
    }

    var isUp: Bool {
        hasEnded.load(ordering: .relaxed)
    }

    /// Whether time is up, looking at the clock.
    func check() -> Bool {
        if !isUp, isOutOfTime() || Task.isCancelled {
            hasEnded.store(true, ordering: .relaxed)
        }
        return isUp
    }

    /// Leaves `schema`'s input types without fields once a check's time is up. Rules can't stop GraphQLSwift from walking
    /// on to the document's end, or through a whole operation at once for its variables, reading them at each field.
    static func limitInputFields(of schema: GraphQLSchema) throws {
        for case let type as GraphQLInputObjectType in schema.typeMap.values {
            let fields = try type.fields()
            type.fields = { current?.check() == true ? [:] : fields }
        }
    }

    /// What `rules` find in `document` until time is up.
    func validate(
        _ document: Document,
        against schema: GraphQLSchema,
        rules: [@Sendable (ValidationContext) -> Visitor]
    ) -> [GraphQLError] {
        guard !isUp else {
            return []
        }
        return Self.$current.withValue(self) {
            GraphQL.validate(schema: schema, ast: document, rules: stopping(rules))
        }
    }

    /// `rules`, done with the document once time is up. Of those returned, only the first looks at the clock itself, at each node.
    private func stopping(
        _ rules: [@Sendable (ValidationContext) -> Visitor]
    ) -> [@Sendable (ValidationContext) -> Visitor] {
        [{ _ in Visitor(enter: { _, _, _, _, _ in self.check() ? .break : .continue }) }] + rules.map { rule in
            { context in
                let visitor = rule(context)
                return Visitor(
                    enter: { node, key, parent, path, ancestors in
                        self.isUp ? .break : visitor.enter(node: node, key: key, parent: parent, path: path, ancestors: ancestors)
                    },
                    leave: { node, key, parent, path, ancestors in
                        visitor.leave(node: node, key: key, parent: parent, path: path, ancestors: ancestors)
                    }
                )
            }
        }
    }
}
