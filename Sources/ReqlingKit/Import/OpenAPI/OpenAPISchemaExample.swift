import Foundation
internal import ReqlingYAML

/// A request example made from a JSON Schema: a value the schema gives (`const`, `examples`, `example`, `default`, its
/// first `enum`), else one by type and format, objects with every property but `readOnly` ones and lists with one item.
/// `allOf` merges, and `oneOf` and `anyOf` merge their first non-null choice, its discriminator set, into what the
/// schema says itself. A schema that refers back to one it's inside stops there, and depth and size are capped, so a
/// recursive or huge schema still makes an example, noted as cut short.
struct OpenAPISchemaExample {
    static let maximumDepth = 10
    static let maximumNodes = 5_000

    let resolver: OpenAPIResolver
    /// 3.1+: a `$ref`'s sibling keywords combine with its target (`OpenAPIDocument.refSiblingsCombine`).
    let siblingsCombine: Bool
    private(set) var isCutShort = false
    private(set) var failures: [OpenAPIReferenceFailure] = []
    private var nodes = 0
    /// How often what an object is made of led back to one it's inside.
    private var returns = 0

    init(resolver: OpenAPIResolver, siblingsCombine: Bool) {
        self.resolver = resolver
        self.siblingsCombine = siblingsCombine
    }

    mutating func example(_ schema: OpenAPINode, depth: Int = 0, references: References = References()) -> YAMLValue? {
        nodes += 1
        guard nodes <= Self.maximumNodes else {
            isCutShort = true
            return nil
        }
        guard depth <= Self.maximumDepth else {
            return nil
        }
        var references = references
        guard let schema = target(of: schema, depth: depth, references: &references) else {
            return nil
        }
        if case .combined(let parts) = schema {
            return merged(parts, depth: depth, references: references)
        }
        guard case .schema(let node) = schema else {
            return nil
        }
        if let given = Self.givenValue(node) {
            return given
        }
        if let parts = node["allOf"]?.elements, !parts.isEmpty {
            let own = node.value.members?.filter { $0.key != "allOf" } ?? []
            return merged(parts + [OpenAPINode(value: .object(own), document: node.document)], depth: depth, references: references)
        }
        if let choice = Self.choices(of: node).first {
            let returnsBefore = returns
            let value = example(choice.chosen, depth: depth + 1, references: references)
            if value == nil, returns > returnsBefore {
                // Without what the choice adds, this would be a stub of an object it's already inside.
                return nil
            }
            return adding(value, of: choice.keyword, to: node, depth: depth, references: references)
                .map { Self.naming(choice.chosen, of: node, in: $0) }
        }
        return typed(node, depth: depth, references: references)
    }

    /// The references an example is inside, and those that were followed before the object being made.
    struct References {
        fileprivate var all: Set<String> = []
        fileprivate var enclosing: Set<String> = []

        /// For a member or item of the object being made.
        fileprivate var nested: References {
            References(all: all, enclosing: all)
        }
    }

    private enum Target {
        case schema(OpenAPINode)
        case combined([OpenAPINode])
    }

    /// The schema a `$ref` leads to, combined with its siblings where they combine; `nil` for a reference the
    /// example is already inside, or one that can't be followed.
    private mutating func target(of schema: OpenAPINode, depth: Int, references: inout References) -> Target? {
        guard let key = resolver.targetKey(of: schema) else {
            return .schema(schema)
        }
        guard references.all.insert(key).inserted else {
            returns += references.enclosing.contains(key) ? 1 : 0
            return nil
        }
        switch resolver.resolveSchema(schema, siblingsCombine: siblingsCombine) {
        case .success(let parts):
            return parts.count == 1 ? .schema(parts[0]) : .combined(parts)
        case .failure(let failure):
            failures.append(failure)
            return nil
        }
    }

    static func givenValue(_ schema: OpenAPINode) -> YAMLValue? {
        if let value = schema["const"]?.value ?? schema["examples"]?.value.array?.first ?? schema["example"]?.value ?? schema["default"]?.value {
            return value
        }
        return schema["enum"]?.value.array?.first
    }

    private mutating func merged(_ parts: [OpenAPINode], depth: Int, references: References) -> YAMLValue? {
        Self.merged(parts.compactMap { example($0, depth: depth + 1, references: references) })
    }

    /// The parts' examples as one object, members in order, a later part's value winning; the first when they aren't
    /// objects.
    private static func merged(_ values: [YAMLValue]) -> YAMLValue? {
        var members: [YAMLMember] = []
        for member in values.flatMap({ $0.members ?? [] }) {
            if let index = members.firstIndex(where: { $0.key == member.key }) {
                members[index] = member
            } else {
                members.append(member)
            }
        }
        return members.isEmpty ? values.first : .object(members)
    }

    /// The choice taken of each of a schema's `oneOf` and `anyOf`: the first that isn't just `null`.
    static func choices(of schema: OpenAPINode) -> [(keyword: String, chosen: OpenAPINode)] {
        ["oneOf", "anyOf"].compactMap { keyword in
            let choices = schema[keyword]?.elements ?? []
            return (choices.first { $0["type"]?.value.string != "null" } ?? choices.first).map { (keyword, $0) }
        }
    }

    /// A choice's example with what `schema` says beside it, or as it is when it isn't an object. `nil` when neither
    /// has anything to show, as where a choice leads back to a schema it's in.
    private mutating func adding(
        _ value: YAMLValue?, of keyword: String, to schema: OpenAPINode, depth: Int, references: References
    ) -> YAMLValue? {
        if let value, value.members == nil {
            return value
        }
        // `additionalProperties` makes up a member only for an object that has none.
        let taken = value?.members?.isEmpty == false ? [keyword, "additionalProperties"] : [keyword]
        let own = OpenAPINode(value: .object(schema.value.members?.filter { !taken.contains($0.key) } ?? []), document: schema.document)
        let returnsBefore = returns
        let ownValue = example(own, depth: depth + 1, references: references)
        if value == nil, ownValue?.members?.isEmpty == true {
            // What its members led back to goes with them.
            returns = returnsBefore
            return nil
        }
        return Self.merged([ownValue, value].compactMap(\.self))
    }

    /// `schema`'s example with its discriminating property set to name the choice taken.
    private static func naming(_ chosen: OpenAPINode, of schema: OpenAPINode, in value: YAMLValue) -> YAMLValue {
        guard let property = schema["discriminator"]?["propertyName"]?.value.string, case .object(var members) = value,
              let reference = chosen.value["$ref"]?.string else {
            return value
        }
        let mapped = schema["discriminator"]?["mapping"]?.members.first { $0.node.value.string == reference }?.key
        let name = mapped ?? String(reference.split(separator: "/").last ?? "")
        if let index = members.firstIndex(where: { $0.key == property }) {
            members[index] = YAMLMember(key: property, value: .string(name))
        } else {
            members.insert(YAMLMember(key: property, value: .string(name)), at: 0)
        }
        return .object(members)
    }

    private mutating func typed(_ schema: OpenAPINode, depth: Int, references: References) -> YAMLValue? {
        switch Self.type(of: schema) {
        case "object": object(schema, depth: depth, references: references)
        case "array": array(schema, depth: depth, references: references)
        case "string": .string(Self.string(format: schema["format"]?.value.string))
        case "integer", "number": .number(Self.number(schema))
        case "boolean": .bool(true)
        case "null": .null
        default: nil
        }
    }

    /// Its `type`, the first that isn't `null` of a list of them, or what its keywords imply.
    static func type(of schema: OpenAPINode) -> String? {
        switch schema["type"]?.value {
        case .string(let type)?: return type
        case .array(let types)?: return types.compactMap(\.string).first { $0 != "null" } ?? "null"
        default: break
        }
        if schema["properties"] != nil || schema["additionalProperties"] != nil {
            return "object"
        }
        return schema["items"] != nil || schema["prefixItems"] != nil ? "array" : nil
    }

    private mutating func object(_ schema: OpenAPINode, depth: Int, references: References) -> YAMLValue {
        var members: [YAMLMember] = []
        for (name, property) in schema["properties"]?.members ?? [] {
            let resolved = resolver.resolveOrNil(property) ?? property
            guard property["readOnly"]?.value.bool != true, resolved["readOnly"]?.value.bool != true,
                  let value = example(property, depth: depth + 1, references: references.nested) else {
                continue
            }
            members.append(YAMLMember(key: name, value: value))
        }
        if members.isEmpty, let additional = schema["additionalProperties"], additional.value != .bool(false) {
            let value = additional.value == .bool(true) ? nil : example(additional, depth: depth + 1, references: references.nested)
            members.append(YAMLMember(key: "additionalProp1", value: value ?? .object([])))
        }
        return .object(members)
    }

    private mutating func array(_ schema: OpenAPINode, depth: Int, references: References) -> YAMLValue {
        if let prefix = schema["prefixItems"]?.elements {
            return .array(prefix.compactMap { example($0, depth: depth + 1, references: references.nested) })
        }
        guard let items = schema["items"], let item = example(items, depth: depth + 1, references: references.nested) else {
            return .array([])
        }
        return .array([item])
    }

    static func string(format: String?) -> String {
        switch format {
        case "date": "2026-01-01"
        case "date-time": "2026-01-01T00:00:00Z"
        case "time": "12:00:00"
        case "email", "idn-email": "user@example.com"
        case "uri", "url", "uri-reference", "iri", "iri-reference": "https://example.com"
        case "uuid": "3fa85f64-5717-4562-b3fc-2c963f66afa6"
        case "ipv4": "192.0.2.1"
        case "ipv6": "2001:db8::1"
        case "hostname", "idn-hostname": "example.com"
        case "byte": "c3RyaW5n"
        case "binary": ""
        case "password": "password"
        default: "string"
        }
    }

    /// Its `minimum`, one past an integer's 3.1 `exclusiveMinimum`, or 0.
    static func number(_ schema: OpenAPINode) -> String {
        if let minimum = schema["minimum"]?.value, case .number(let text) = minimum {
            return text
        }
        if case .number(let text)? = schema["exclusiveMinimum"]?.value, let bound = Int(text), schema["type"]?.value.string == "integer" {
            let (next, overflows) = bound.addingReportingOverflow(1)
            return overflows ? text : String(next)
        }
        return "0"
    }
}

/// Schema examples, and what forms read from a schema, with any reference that couldn't be followed noted on `owner`.
extension OpenAPIPlanner {
    mutating func schemaExample(_ schema: OpenAPINode?, owner: ImportNote.Owner) -> YAMLValue? {
        guard let schema else {
            return nil
        }
        var generator = OpenAPISchemaExample(resolver: resolver, siblingsCombine: source.document.refSiblingsCombine)
        let value = generator.example(schema)
        for failure in generator.failures {
            note(owner, .reference, failure.message)
        }
        if generator.isCutShort {
            note(owner, .body, "Its example was cut short: its schema is larger than Reqling writes out.")
        }
        return value
    }

    /// The properties an object schema requires, its parts' included. `isExampleGiven` leaves out what its choices
    /// require, since the document's own example can be of another one.
    mutating func requiredProperties(_ schema: OpenAPINode?, isExampleGiven: Bool, owner: ImportNote.Owner) -> Set<String> {
        let parts = parts(of: schema, isExampleGiven: isExampleGiven, owner: owner)
        let required = Set(parts.flatMap { $0["required"]?.value.array ?? [] }.compactMap(\.string))
        // Documents often leave out the property that names the choice. Where none is required, no field is optional.
        return required.isEmpty ? [] : required.union(parts.compactMap { $0["discriminator"]?["propertyName"]?.value.string })
    }

    /// An object schema's properties in order, its parts' included, the first of each name.
    mutating func objectProperties(_ schema: OpenAPINode?, owner: ImportNote.Owner) -> [(name: String, schema: OpenAPINode)] {
        var names: Set<String> = []
        return parts(of: schema, isExampleGiven: false, owner: owner).flatMap { $0["properties"]?.members ?? [] }
            .filter { names.insert($0.key).inserted }
            .map { (name: $0.key, schema: $0.node) }
    }

    /// A schema, with what's beside its reference where that combines, then its `allOf` parts and, unless its example is
    /// given, the choices taken of its `oneOf` and `anyOf`, each followed by its own. What a reference leads to counts
    /// once, since parts can lead back to a schema they're in, or name the same one at every level. Not recursive, since
    /// a document can chain thousands.
    private mutating func parts(of schema: OpenAPINode?, isExampleGiven: Bool, owner: ImportNote.Owner) -> [OpenAPINode] {
        var parts: [OpenAPINode] = []
        var visited: Set<String> = []
        var waiting = schema.map { [(node: $0, isGiven: isExampleGiven)] } ?? []
        while let (next, isGivenAbove) = waiting.popLast() {
            var found: [OpenAPINode] = []
            if let key = resolver.targetKey(of: next), !visited.insert(key).inserted {
                found = source.document.refSiblingsCombine ? [resolver.siblings(of: next)].compactMap(\.self) : []
            } else {
                switch resolver.resolveSchema(next, siblingsCombine: source.document.refSiblingsCombine) {
                case .success(let resolved): found = resolved
                case .failure(let failure): note(owner, .reference, failure.message)
                }
            }
            parts += found
            let isGiven = isGivenAbove || found.contains { OpenAPISchemaExample.givenValue($0) != nil }
            waiting += found.flatMap { part in
                let choices = isGiven ? [] : OpenAPISchemaExample.choices(of: part).map(\.chosen)
                return ((part["allOf"]?.elements ?? []) + choices).map { (node: $0, isGiven: isGiven) }
            }
            .reversed()
        }
        return parts
    }
}
