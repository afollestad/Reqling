@_implementationOnly import GraphQL

extension GraphQLDocumentChecker {
    /// How many fragments may lead into one another. GraphQLSwift recurses along them, and about 600 overflow the stack.
    private static let fragmentDepthLimit = 100

    /// The first fragment to lead through more than `fragmentDepthLimit`, itself included.
    static func tooDeepFragment(in document: Document) -> FragmentDefinition? {
        let fragments = document.definitions.compactMap { $0 as? FragmentDefinition }
        var spreads: [String: Set<String>] = [:]
        for fragment in fragments {
            spreads[fragment.name.value, default: []].formUnion(spreadNames(in: fragment.selectionSet))
        }
        var users: [String: [String]] = [:]
        var unsettled: [String: Int] = [:]
        for (name, spread) in spreads {
            let known = spread.filter { spreads[$0] != nil }
            unsettled[name] = known.count
            known.forEach { users[$0, default: []].append(name) }
        }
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
        // The rest lead into a cycle, where a path can take in each of them before it leaves.
        let cyclicDepth = spreads.count - depths.count + depths.values.reduce(0, max)
        return fragments.first { depths[$0.name.value] ?? cyclicDepth > fragmentDepthLimit }
    }

    private static func spreadNames(in selectionSet: SelectionSet) -> Set<String> {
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
