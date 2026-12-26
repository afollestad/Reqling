internal import ReqlingYAML

/// Any JSON value, as Postman's exports are read. Their fields change shape between versions and apps (a URL is a
/// string or an object, a header list an array or text, a variable's value any JSON), so the importer reads a tree and
/// takes what each field holds rather than decoding fixed types that would reject a whole file over one field.
enum PostmanJSON: Hashable, Sendable {
    case string(String)
    /// The number as written, since a `Double` would change a long ID.
    case number(String)
    case bool(Bool)
    case null
    case array([PostmanJSON])
    case object([String: PostmanJSON])

    /// The first of a repeated key counts.
    init(_ value: YAMLValue) {
        switch value {
        case .null: self = .null
        case .bool(let isTrue): self = .bool(isTrue)
        case .number(let text): self = .number(text)
        case .string(let text): self = .string(text)
        case .array(let values): self = .array(values.map(PostmanJSON.init))
        case .object(let members):
            self = .object(Dictionary(members.map { ($0.key, PostmanJSON($0.value)) }) { first, _ in first })
        }
    }

    subscript(key: String) -> PostmanJSON? {
        if case .object(let fields) = self {
            return fields[key]
        }
        return nil
    }

    var string: String? {
        if case .string(let value) = self {
            return value
        }
        return nil
    }

    var bool: Bool? {
        if case .bool(let value) = self {
            return value
        }
        return nil
    }

    var array: [PostmanJSON]? {
        if case .array(let values) = self {
            return values
        }
        return nil
    }

    var object: [String: PostmanJSON]? {
        if case .object(let fields) = self {
            return fields
        }
        return nil
    }

    /// The value as Reqling stores a variable's or field's text: a string or number as it is, a boolean as JSON writes
    /// it, `null` as empty, and an array or object as compact JSON with sorted keys.
    var text: String {
        sorted.fieldText
    }

    private var sorted: YAMLValue {
        switch self {
        case .string(let value): .string(value)
        case .number(let text): .number(text)
        case .bool(let value): .bool(value)
        case .null: .null
        case .array(let values): .array(values.map(\.sorted))
        case .object(let fields): .object(fields.sorted { $0.key < $1.key }.map { YAMLMember(key: $0.key, value: $0.value.sorted) })
        }
    }

    /// Text that Postman writes either as one string or as an array of lines, such as a script's `exec`.
    var lines: String? {
        switch self {
        case .string(let value): value
        case .array(let values): values.map(\.text).joined(separator: "\n")
        default: nil
        }
    }
}
