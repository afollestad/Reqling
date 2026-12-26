import Foundation

/// Reads YAML through libyaml into `YAMLValue`s. Plain scalars are typed by YAML 1.2's core schema
/// (`YAMLScalars`) rather than YAML 1.1's, which reads `no`, `on`, and `012` as a boolean, a boolean, and an
/// octal number; JSON is YAML 1.2, so JSON text reads as JSON means it.
public enum YAML {
    /// How many lists and mappings a value may sit within, aliases followed, so that code walking it can't exhaust the
    /// stack: `OrderedJSONParser.maxDepth`, since a document may be read as either.
    public static let maxDepth = 100

    /// One document's data; `null` for text with none. Throws when the text holds more than one document.
    ///
    /// `maximumSize` bounds what aliases, and keys within keys, expand to, against a bomb whose text is tiny: each value
    /// counts as one, and every 16 bytes of its text as one more, a list's or mapping's when it's a key being its JSON.
    /// By default it's generous for any document written out in full.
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
        // `maxDepth` levels of mappings take more than the stack of a dispatch queue's or a task's thread in a Debug build.
        return try onDeepStack { () throws(YAMLError) in
            var reader = try YAMLReader(text, budget: budget)
            return try reader.documents()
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

    public static func parseAll(_ data: Data, maximumSize: Int? = nil) throws(YAMLError) -> [YAMLValue] {
        try parseAll(try text(data), maximumSize: maximumSize)
    }

    private static func text(_ data: Data) throws(YAMLError) -> String {
        guard var text = String(data: data, encoding: .utf8) else {
            throw YAMLError(message: "It isn't UTF-8 text.")
        }
        // A second one: Foundation drops the first, and libyaml would count one as a column.
        if text.unicodeScalars.first == "\u{FEFF}" {
            text.unicodeScalars.removeFirst()
        }
        return text
    }
}

/// Reads libyaml's events into `YAMLValue`s. A few lines of aliases can stand for billions of values, or gigabytes of
/// text; `budget` counts what's made (`YAML.parse`), an alias's as much as what it names holds, and stops there.
private struct YAMLReader {
    private let events: YAMLEvents
    private var budget: Int
    /// The lists and mappings around the event being read, and the most around any read within the one being read.
    private var depth = 0
    private var deepest = 0
    private var anchors: [String: Anchored] = [:]

    /// What an anchor names, read once: its value, a scalar's text, how much of the budget it took, and how many levels
    /// it nests.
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

    /// What makes a key a repeat: a scalar's text and tag (`1` isn't `"1"`), an alias's name, not what it names, or the
    /// JSON a list or mapping reads as.
    private enum Spelling: Hashable {
        case scalar(ExactText, tag: ExactText?)
        case alias(String)
        case collection(ExactText)

        /// Cut short to go in an error, since a small document can spell a key megabytes long.
        var shown: String {
            let text = switch self {
            case .scalar(let text, _), .collection(let text): text.text
            case .alias(let name): "*\(name)"
            }
            let start = String(String.UnicodeScalarView(text.unicodeScalars.prefix(100)))
            return start.utf8.count == text.utf8.count ? text : start + "…"
        }
    }

    init(_ text: String, budget: Int) throws(YAMLError) {
        events = try YAMLEvents(text)
        self.budget = budget
    }

    mutating func documents() throws(YAMLError) -> [YAMLValue] {
        var documents: [YAMLValue] = []
        while case .documentStart = try events.next().kind {
            documents.append(try value(try events.next()))
        }
        return documents
    }

    private mutating func value(_ event: YAMLEvent) throws(YAMLError) -> YAMLValue {
        if let alias = try alias(event) {
            return alias.value
        }
        let (start, outerDeepest) = (budget, deepest)
        deepest = depth
        try spend(1)
        let value = try unaliased(event)
        if let anchor = event.anchor {
            let text: String? = if case .scalar(let text) = event.kind { text } else { nil }
            anchors[anchor] = Anchored(value: value, text: text, cost: start - budget, height: deepest - depth)
        }
        deepest = max(deepest, outerDeepest)
        return value
    }

    private mutating func unaliased(_ event: YAMLEvent) throws(YAMLError) -> YAMLValue {
        if case .scalar(let text) = event.kind {
            try spend(text.utf8.count / 16)
            return YAMLScalars.value(of: text, tag: event.tag)
        }
        try nest(1, at: event)
        depth += 1
        defer { depth -= 1 }
        if case .mappingStart = event.kind {
            return .object(try members())
        }
        var values: [YAMLValue] = []
        while let element = try nextInCollection() {
            values.append(try value(element))
        }
        return .array(values)
    }

    /// The next item of the innermost list or mapping; `nil` at its end.
    private func nextInCollection() throws(YAMLError) -> YAMLEvent? {
        let event = try events.next()
        if case .end = event.kind {
            return nil
        }
        return event
    }

    /// Notes that `event` puts `levels` more around what it holds.
    private mutating func nest(_ levels: Int, at event: YAMLEvent) throws(YAMLError) {
        guard depth + levels <= YAML.maxDepth else {
            throw YAMLError(message: "It nests more than \(YAML.maxDepth) levels deep.", line: event.line, column: event.column)
        }
        deepest = max(deepest, depth + levels)
    }

    private mutating func spend(_ cost: Int) throws(YAMLError) {
        budget -= cost
        guard budget >= 0 else {
            throw .tooLarge
        }
    }

    /// What `event` stands for when it's an alias, charged to the budget; `nil` when it isn't one.
    private mutating func alias(_ event: YAMLEvent) throws(YAMLError) -> Anchored? {
        guard case .alias(let name) = event.kind else {
            return nil
        }
        guard let anchored = anchors[name] else {
            throw YAMLError(message: "It has an alias that names nothing.", line: event.line, column: event.column)
        }
        try spend(anchored.cost)
        try nest(anchored.height, at: event)
        return anchored
    }

    /// A mapping's members in order. A plain `<<` key merges in the mapping it names, or each of a list of them, at
    /// its place: the mapping's own keys win over merged ones, and an earlier merged mapping over a later one. A key
    /// that reads the same twice (`1` and `"1"`, or by an alias) keeps its first place and its last value, as JSON
    /// readers do; one with the same `Spelling` twice is an error.
    private mutating func members() throws(YAMLError) -> [YAMLMember] {
        // Read in document order, which decides the anchor an alias names.
        var entries: [Entry] = []
        var ownKeys: Set<ExactText> = []
        var spellings: Set<Spelling> = []
        while let key = try nextInCollection() {
            let text = try text(of: key)
            let spelling = Self.spelling(of: key, reading: text)
            guard spellings.insert(spelling).inserted else {
                throw YAMLError(message: "A mapping repeats the key “\(spelling.shown)”.", line: key.line, column: key.column)
            }
            let event = try events.next()
            if spelling == .scalar("<<", tag: nil) {
                entries.append(.merged(try Self.merged(try value(event), at: event)))
            } else {
                entries.append(.own(YAMLMember(key: text, value: try value(event))))
                ownKeys.insert(ExactText(text))
            }
        }
        var members: [YAMLMember] = []
        var indices: [ExactText: Int] = [:]
        for entry in entries {
            switch entry {
            case .own(let member):
                if let index = indices[ExactText(member.key)] {
                    members[index] = member
                } else {
                    indices[ExactText(member.key)] = members.count
                    members.append(member)
                }
            case .merged(let sources):
                for member in sources where !ownKeys.contains(ExactText(member.key)) && indices[ExactText(member.key)] == nil {
                    indices[ExactText(member.key)] = members.count
                    members.append(member)
                }
            }
        }
        return members
    }

    /// The members a `<<` key brings in, an earlier mapping's before a later one's, which may repeat its keys.
    private static func merged(_ value: YAMLValue, at event: YAMLEvent) throws(YAMLError) -> [YAMLMember] {
        let sources: [YAMLValue] = if case .array(let values) = value { values } else { [value] }
        var result: [YAMLMember] = []
        for source in sources {
            guard case .object(let members) = source else {
                throw YAMLError(
                    message: "A << merge key needs a mapping or a list of mappings.",
                    line: event.line,
                    column: event.column
                )
            }
            result += members
        }
        return result
    }

    /// A key as JSON holds it: a scalar's text, or a list's or mapping's JSON.
    private mutating func text(of key: YAMLEvent) throws(YAMLError) -> String {
        if let alias = try alias(key) {
            return if let text = alias.text { text } else { try json(of: alias.value) }
        }
        let value = try value(key)
        guard case .scalar(let text) = key.kind else {
            return try json(of: value)
        }
        return text
    }

    /// Counted, since each level of keys within keys escapes the one inside it, doubling the text. An alias's text, shared
    /// until then, is written out each time, so no more than the budget allows is.
    private mutating func json(of value: YAMLValue) throws(YAMLError) -> String {
        let text = value.jsonText(stoppingPast: (budget + 1) * 16)
        try spend(text.utf8.count / 16)
        return text
    }

    private static func spelling(of key: YAMLEvent, reading text: String) -> Spelling {
        switch key.kind {
        case .scalar: .scalar(ExactText(text), tag: key.tag.map { ExactText($0) })
        case .alias(let name): .alias(name)
        default: .collection(ExactText(text))
        }
    }
}
