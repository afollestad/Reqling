import Foundation
@_implementationOnly import Yams

/// Reads YAML through Yams (libyaml) into `YAMLValue`s. Plain scalars are typed by YAML 1.2's core schema
/// (`YAMLScalars`) rather than Yams' YAML 1.1 defaults, which read `no`, `on`, and `012` as a boolean, a boolean, and an
/// octal number; JSON is YAML 1.2, so JSON text reads as JSON means it.
public enum YAML {
    /// How many lists and mappings a value may sit within, aliases followed, so that code walking it can't exhaust the
    /// stack: `OrderedJSONParser.maxDepth`, since a document may be read as either.
    public static let maxDepth = 100

    /// One document's data; `null` for text with none. Throws when the text holds more than one document.
    ///
    /// `maximumSize` bounds what aliases expand to, against an alias bomb whose text is tiny: each value counts as one,
    /// and every 16 bytes of its text as one more. By default it's generous for any document written out in full.
    public static func parse(_ text: String, maximumSize: Int? = nil) throws(YAMLError) -> YAMLValue {
        let documents = try parseAll(text, maximumSize: maximumSize)
        guard documents.count <= 1 else {
            throw YAMLError(message: "It holds \(documents.count) documents where one was expected.")
        }
        return documents.first ?? .null
    }

    /// `data` read as UTF-8, a leading byte order mark dropped.
    public static func parse(_ data: Data, maximumSize: Int? = nil) throws(YAMLError) -> YAMLValue {
        try parse(try text(data), maximumSize: maximumSize)
    }

    /// Every document in a stream, in order, as a response of several `---` documents holds.
    public static func parseAll(_ text: String, maximumSize: Int? = nil) throws(YAMLError) -> [YAMLValue] {
        let budget = maximumSize ?? max(1_000_000, text.utf8.count * 2)
        // Yams composes by recursing, before `maxDepth` can be checked, through about 2,000 levels at most: libyaml stops
        // at 1,000 but doesn't count some. That overflows the stack of a dispatch queue's or a task's thread.
        return try onDeepStack { () throws(YAMLError) in
            try documents(in: text, budget: budget)
        }
    }

    /// Runs `body` to its end on a thread of its own, whose stack is twice the main thread's.
    private static func onDeepStack(_ body: @escaping @Sendable () throws(YAMLError) -> [YAMLValue]) throws(YAMLError) -> [YAMLValue] {
        let done = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var result = Result<[YAMLValue], YAMLError>.success([])
        let thread = Thread {
            result = Result(catching: body)
            done.signal()
        }
        thread.stackSize = 16 * 1024 * 1024
        // The caller, which may be the main thread, waits for it.
        thread.qualityOfService = .userInteractive
        thread.start()
        done.wait()
        return try result.get()
    }

    private static func documents(in text: String, budget: Int) throws(YAMLError) -> [YAMLValue] {
        let source = try YAMLAliasText(text)
        var converter = YAMLConverter(source: source, budget: budget)
        var documents: [YAMLValue] = []
        do {
            let parser = try Parser(yaml: source.text, resolver: YAMLScalars.resolver, encoding: .utf8)
            while let node = try parser.nextRoot() {
                documents.append(try converter.value(node))
            }
        } catch let error as YAMLError {
            throw error
        } catch let error as YamlError {
            throw YAMLError(error, in: source)
        } catch {
            throw YAMLError(message: error.localizedDescription)
        }
        return documents
    }

    public static func parseAll(_ data: Data, maximumSize: Int? = nil) throws(YAMLError) -> [YAMLValue] {
        try parseAll(try text(data), maximumSize: maximumSize)
    }

    private static func text(_ data: Data) throws(YAMLError) -> String {
        guard var text = String(data: data, encoding: .utf8) else {
            throw YAMLError(message: "It isn't UTF-8 text.")
        }
        if text.hasPrefix("\u{FEFF}") {
            text.removeFirst()
        }
        return text
    }
}

/// Yams' composed nodes to `YAMLValue`s, with the aliases `YAMLAliasText` hid from Yams resolved here. A few lines of
/// aliases can stand for billions of values, or gigabytes of text; `budget` counts what's made (`YAML.parse`), an alias's
/// as much as what it names holds, and stops there.
private struct YAMLConverter {
    let source: YAMLAliasText
    var budget: Int
    /// The lists and mappings around the node being read, and the most around any read within the one being read.
    private var depth = 0
    private var deepest = 0
    private var anchors: [String: Anchored] = [:]

    /// What an anchor names, converted once: its value, a scalar's text, how much of the budget it took, and how many
    /// levels it nests.
    private struct Anchored {
        let value: YAMLValue
        let text: String?
        let cost: Int
        let height: Int
    }

    /// One pair of a mapping, read: a member of its own, or those a merge key brings in.
    private enum Entry {
        case own(YAMLMember)
        case merged([YAMLMember])
    }

    init(source: YAMLAliasText, budget: Int) {
        self.source = source
        self.budget = budget
    }

    mutating func value(_ node: Node) throws(YAMLError) -> YAMLValue {
        if let alias = try alias(node) {
            return alias.value
        }
        let (start, outerDeepest) = (budget, deepest)
        deepest = depth
        try spend(1)
        let value = try unaliased(node)
        if let anchor = node.anchor {
            let text = node.scalar.map { source.restored($0.string) }
            anchors[anchor.rawValue] = Anchored(value: value, text: text, cost: start - budget, height: deepest - depth)
        }
        deepest = max(deepest, outerDeepest)
        return value
    }

    private mutating func unaliased(_ node: Node) throws(YAMLError) -> YAMLValue {
        switch node {
        case .scalar(let scalar):
            let text = source.restored(scalar.string)
            try spend(text.utf8.count / 16)
            return YAMLScalars.value(of: text, tag: node.tag.description)
        case .sequence(let sequence):
            try nest(1, at: node)
            depth += 1
            defer { depth -= 1 }
            var values: [YAMLValue] = []
            for element in sequence {
                values.append(try self.value(element))
            }
            return .array(values)
        case .mapping(let mapping):
            try nest(1, at: node)
            depth += 1
            defer { depth -= 1 }
            return .object(try members(of: mapping))
        case .alias:
            throw Self.unknownAlias(node)
        }
    }

    /// Notes that `node` puts `levels` more around what it holds.
    private mutating func nest(_ levels: Int, at node: Node) throws(YAMLError) {
        guard depth + levels <= YAML.maxDepth else {
            let message = "It nests more than \(YAML.maxDepth) levels deep."
            throw YAMLError(message: message, line: node.mark?.line, column: node.mark?.column)
        }
        deepest = max(deepest, depth + levels)
    }

    private mutating func spend(_ cost: Int) throws(YAMLError) {
        budget -= cost
        guard budget >= 0 else {
            throw .tooLarge
        }
    }

    /// What `node` stands for when it's an alias, charged to the budget; `nil` when it isn't one.
    private mutating func alias(_ node: Node) throws(YAMLError) -> Anchored? {
        guard let scalar = node.scalar, scalar.style == .plain, let name = source.aliasName(scalar.string) else {
            return nil
        }
        // An alias can't have an anchor or a tag of its own.
        guard node.anchor == nil, node.tag.description == YAMLScalars.plainTag, let anchored = anchors[name] else {
            throw Self.unknownAlias(node)
        }
        try spend(anchored.cost)
        try nest(anchored.height, at: node)
        return anchored
    }

    /// The mapping's members in order. A plain `<<` key merges in the mapping it names, or each of a list of them, at
    /// its place: the mapping's own keys win over merged ones, and an earlier merged mapping over a later one. A key
    /// spelled the same twice (`1` and `"1"`, or by an alias) keeps its first place and its last value, as JSON readers do.
    private mutating func members(of mapping: Node.Mapping) throws(YAMLError) -> [YAMLMember] {
        // Read in document order, which decides the anchor an alias names.
        var entries: [Entry] = []
        var ownKeys: Set<String> = []
        for (key, node) in mapping {
            if Self.isMergeKey(key) {
                entries.append(.merged(try Self.merged(try value(node), at: node)))
            } else {
                let member = YAMLMember(key: try text(of: key), value: try value(node))
                ownKeys.insert(member.key)
                entries.append(.own(member))
            }
        }
        var members: [YAMLMember] = []
        var indices: [String: Int] = [:]
        for entry in entries {
            switch entry {
            case .own(let member):
                if let index = indices[member.key] {
                    members[index] = member
                } else {
                    indices[member.key] = members.count
                    members.append(member)
                }
            case .merged(let sources):
                for member in sources where !ownKeys.contains(member.key) && indices[member.key] == nil {
                    indices[member.key] = members.count
                    members.append(member)
                }
            }
        }
        return members
    }

    /// The members a `<<` key brings in, an earlier mapping's before a later one's, which may repeat its keys.
    private static func merged(_ value: YAMLValue, at node: Node) throws(YAMLError) -> [YAMLMember] {
        let sources: [YAMLValue] = if case .array(let values) = value { values } else { [value] }
        var result: [YAMLMember] = []
        for source in sources {
            guard case .object(let members) = source else {
                throw YAMLError(
                    message: "A << merge key needs a mapping or a list of mappings.",
                    line: node.mark?.line,
                    column: node.mark?.column
                )
            }
            result += members
        }
        return result
    }

    private mutating func text(of key: Node) throws(YAMLError) -> String {
        if let alias = try alias(key) {
            return alias.text ?? alias.value.jsonText()
        }
        let value = try value(key)
        return key.scalar.map { source.restored($0.string) } ?? value.jsonText()
    }

    private static func isMergeKey(_ key: Node) -> Bool {
        key.scalar?.string == "<<" && key.tag.description == YAMLScalars.plainTag
    }

    private static func unknownAlias(_ node: Node) -> YAMLError {
        YAMLError(message: "It has an alias that names nothing.", line: node.mark?.line, column: node.mark?.column)
    }
}

extension YAMLError {
    /// Yams' error as one message and where, without the snippet of the text Yams' own description quotes.
    init(_ error: YamlError, in source: YAMLAliasText) {
        switch error {
        case .scanner(let context, let problem, let mark, _),
             .parser(let context, let problem, let mark, _),
             .composer(let context, let problem, let mark, _):
            self.init(message: Self.sentence(context.map { "\($0.text), \(problem)" } ?? problem), line: mark.line, column: mark.column)
        case .reader(let problem, let offset, _, _):
            let line = offset.map { source.text.prefix($0).count(where: \.isNewline) + 1 }
            self.init(message: Self.sentence(problem), line: line)
        case .duplicatedKeysInMapping(let duplicates, let context):
            let listed = duplicates.map { "“\(source.restored($0))”" }.joined(separator: ", ")
            self.init(message: "A mapping repeats the key \(listed).", line: context.mark.line, column: context.mark.column)
        default:
            self.init(message: String(describing: error))
        }
    }

    /// libyaml's lower-case phrase (`did not find expected key`) as a sentence.
    private static func sentence(_ phrase: String) -> String {
        "\(phrase.prefix(1).uppercased())\(phrase.dropFirst())."
    }
}
