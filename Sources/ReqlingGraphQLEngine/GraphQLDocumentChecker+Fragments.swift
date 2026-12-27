@_implementationOnly import GraphQL

extension GraphQLDocumentChecker {
    /// How many fragments may lead into one another. GraphQLSwift recurses along them, and about 600 overflow the stack.
    private static let fragmentDepthLimit = 100
    /// How much text one step of a rule may go through, which takes GraphQLSwift about ten seconds. Only errors take that
    /// long, and a correct document is counted as if it were all wrong.
    private static let textLimit = 3_000_000_000

    /// Why `document`, read from `text`, can't be checked: its fragments lead too deep into one another, or one step of a
    /// rule, which `timer` can't interrupt, could name so many nodes in its errors that looking for line breaks in the
    /// whole text for each takes too long.
    static func obstacle(to document: Document, text: String, timer: GraphQLCheckTimer) -> GraphQLError? {
        let fragments = document.definitions.compactMap { $0 as? FragmentDefinition }
        var facts: [String: FragmentFacts] = [:]
        for fragment in fragments {
            facts[fragment.name.value, default: FragmentFacts()].add(fragment)
        }
        let spreads = facts.mapValues { $0.spreads.filter { facts[$0] != nil } }
        let depths = depths(of: spreads)
        // The rest lead into a cycle, where a path can take in each of them before it leaves.
        let cyclic = facts.filter { depths[$0.key] == nil }.values
        let cyclicDepth = cyclic.count + depths.values.reduce(0, max)
        if let fragment = fragments.first(where: { depths[$0.name.value] ?? cyclicDepth > fragmentDepthLimit }) {
            return GraphQLError(message: "This document's fragments lead too deep into one another to check.", nodes: [fragment])
        }

        // A line break takes as long as about 32 bytes.
        let length = text.utf8.reduce(1) { $0 + ([0x0A, 0x0D].contains($1) ? 32 : 1) }
        let nodeLimit = textLimit / length
        // Every cycle can be reported at the first fragment, by the spreads around it, every unused fragment at the end, and
        // every repeat in a list at once.
        let outsideCycles = Self.depths(of: users(of: spreads)).merging(depths) { $1 }
        let inCycles = facts.filter { outsideCycles[$0.key] == nil }.values
        var nodes = max(inCycles.reduce(0) { $0 + $1.spreadCount } * inCycles.count, fragments.count, longestList(in: document))
        for case let operation as OperationDefinition in document.definitions where nodes <= nodeLimit && !timer.check() {
            // At each operation, its unused variables, and each use of one, beside its definition or the operation.
            let used = usedVariables(of: operation, facts: facts)
            let names = Set(used)
            nodes = 2 * used.count + operation.variableDefinitions.count { !names.contains($0.variable.name.value) }
        }
        guard nodes > nodeLimit, let definition = document.definitions.first else {
            return nil
        }
        return GraphQLError(message: "This document has too many variables, fragments, directives or arguments to check.", nodes: [definition])
    }

    /// The most nodes a rule names at once for one list of directives, each with the one it repeats, or of arguments or
    /// variables.
    private static func longestList(in document: Document) -> Int {
        document.definitions.reduce(0) { longest, definition in
            switch definition {
            case let operation as OperationDefinition:
                let variables = operation.variableDefinitions.reduce(operation.variableDefinitions.count) {
                    max($0, longestList(of: $1.directives))
                }
                return max(longest, variables, longestList(of: operation.directives), longestList(in: operation.selectionSet))
            case let fragment as FragmentDefinition:
                return max(longest, longestList(of: fragment.directives), longestList(in: fragment.selectionSet))
            default:
                return longest
            }
        }
    }

    private static func longestList(in selectionSet: SelectionSet) -> Int {
        selectionSet.selections.reduce(0) { longest, selection in
            switch selection {
            case let spread as FragmentSpread:
                max(longest, longestList(of: spread.directives))
            case let field as Field:
                max(longest, field.arguments.count, longestList(of: field.directives), field.selectionSet.map(longestList(in:)) ?? 0)
            case let fragment as InlineFragment:
                max(longest, longestList(of: fragment.directives), longestList(in: fragment.selectionSet))
            default:
                longest
            }
        }
    }

    private static func longestList(of directives: [GraphQL.Directive]) -> Int {
        directives.reduce(2 * directives.count) { max($0, $1.arguments.count) }
    }

    /// The fragments that spread each.
    private static func users(of spreads: [String: Set<String>]) -> [String: Set<String>] {
        spreads.reduce(into: spreads.mapValues { _ in [] }) { users, fragment in
            fragment.value.forEach { users[$0, default: []].insert(fragment.key) }
        }
    }

    /// How many fragments each leads through, itself included, for those that lead into no cycle.
    private static func depths(of spreads: [String: Set<String>]) -> [String: Int] {
        let users = users(of: spreads)
        var unsettled = spreads.mapValues(\.count)
        // From the fragments that spread none, back to those that spread them.
        var depths: [String: Int] = [:]
        var ready = unsettled.filter { $0.value == 0 }.map(\.key)
        while let name = ready.popLast() {
            depths[name] = 1 + (spreads[name] ?? []).compactMap { depths[$0] }.reduce(0, max)
            for user in users[name] ?? [] {
                unsettled[user, default: 0] -= 1
                if unsettled[user] == 0 {
                    ready.append(user)
                }
            }
        }
        return depths
    }

    /// Each use of a variable in `operation`, its own directives included, and the fragments it leads to.
    private static func usedVariables(of operation: OperationDefinition, facts: [String: FragmentFacts]) -> [String] {
        var used = variables(in: tokens(from: operation.loc?.startToken, toEndOf: operation.selectionSet))
        var reached: Set<String> = []
        var next = spreadNames(in: operation.selectionSet)
        while let name = next.popFirst() {
            if reached.insert(name).inserted, let fragment = facts[name] {
                used += fragment.usedVariables
                next.formUnion(fragment.spreads)
            }
        }
        return used
    }

    /// The variables used in `tokens`, without those an operation defines, which a colon follows.
    fileprivate static func variables(in tokens: [Token]) -> [String] {
        tokens.compactMap { $0.kind == .dollar && $0.next?.next?.kind != .colon ? $0.next?.value : nil }
    }

    fileprivate static func spreadNames(in selectionSet: SelectionSet) -> Set<String> {
        var names: Set<String> = []
        for selection in selectionSet.selections {
            switch selection {
            case let spread as FragmentSpread: names.insert(spread.name.value)
            case let field as Field: field.selectionSet.map { names.formUnion(spreadNames(in: $0)) }
            case let fragment as InlineFragment: names.formUnion(spreadNames(in: fragment.selectionSet))
            default: break
            }
        }
        return names
    }
}

/// What a document's fragments of one name hold, together.
private struct FragmentFacts {
    var spreads: Set<String> = []
    /// Every spread, repeated and inline ones included.
    var spreadCount = 0
    var usedVariables: [String] = []

    mutating func add(_ fragment: FragmentDefinition) {
        spreads.formUnion(GraphQLDocumentChecker.spreadNames(in: fragment.selectionSet))
        let tokens = GraphQLDocumentChecker.tokens(from: fragment.loc?.startToken, toEndOf: fragment.selectionSet)
        spreadCount += tokens.count { $0.kind == .spread }
        usedVariables += GraphQLDocumentChecker.variables(in: tokens)
    }
}
