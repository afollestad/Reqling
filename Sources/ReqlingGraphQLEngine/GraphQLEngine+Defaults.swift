import Foundation
@_implementationOnly import GraphQL

/// GraphQLSwift reads an SDL schema's defaults into values as it builds it, then prints them to introspect it. That
/// recurses without end on an input type whose default leads back to it, prints what is inside a long list or object
/// twice as often at each level around it, and loses the default of an argument that leaves out a field. So a schema
/// file is built without its defaults, which go back into its introspection as they were written.
extension GraphQLEngine {
    struct Default {
        let text: String
        /// Whether its type ends in `!`. That goes as well, or a directive's argument would be missing wherever a schema
        /// leaves it to its default.
        let isRequiredType: Bool
    }

    /// `sdl` with no defaults, and with an empty string for any list or object given to a directive, which GraphQLSwift
    /// prints the same way in place of the string `@deprecated` or `@specifiedBy` takes.
    static func withoutDefaults(_ sdl: String) throws -> (sdl: String, defaults: [[String]: Default]) {
        let document = try parse(source: source(sdl))
        var text = Array(sdl.utf8)
        func blank(_ first: Token, through last: Token) {
            for index in first.start..<last.end {
                text[index] = UInt8(ascii: " ")
            }
        }

        var defaults: [[String]: Default] = [:]
        // Of a type or field defined twice, GraphQLSwift keeps the last, and an extension over any definition.
        let extensions = document.definitions.filter(isExtension)
        for (path, input) in inputValues(in: document.definitions.filter { !isExtension($0) } + extensions) {
            defaults[path] = nil
            guard let value = input.defaultValue, let first = value.loc?.startToken, let equals = token(before: first) else {
                continue
            }
            blank(equals, through: closing(first))
            let isRequiredType = input.type is NonNullType
            if isRequiredType, let mark = token(before: equals) {
                blank(mark, through: mark)
            }
            defaults[path] = Default(text: Self.text(of: value), isRequiredType: isRequiredType)
        }

        let definedDirectives = Set(document.definitions.compactMap { ($0 as? DirectiveDefinition)?.name.loc?.start })
        var isInDirective = false
        var next = document.loc?.startToken
        while let current = next {
            next = current.next
            switch current.kind {
            case .openingParenthesis:
                let name = token(before: current)
                isInDirective = name.flatMap(token(before:))?.kind == .at && name.map { !definedDirectives.contains($0.start) } == true
            case .closingParenthesis:
                isInDirective = false
            case .openingBracket where isInDirective, .openingBrace where isInDirective:
                let last = closing(current)
                blank(current, through: last)
                text[current.start] = UInt8(ascii: "\"")
                text[current.start + 1] = UInt8(ascii: "\"")
                next = last.next
            default:
                break
            }
        }
        // swiftlint:disable:next optional_data_string_conversion
        return (String(decoding: text, as: UTF8.self), defaults)
    }

    /// Puts `defaults` back into the introspection of the schema they were taken from.
    static func restoring(_ defaults: [[String]: Default], in introspection: Data) -> Data {
        guard !defaults.isEmpty,
              var response = try? JSONSerialization.jsonObject(with: introspection) as? [String: Any],
              var data = response["data"] as? [String: Any],
              var schema = data["__schema"] as? [String: Any] else {
            return introspection
        }
        func restored(_ inputs: Any?, of path: [String]) -> Any? {
            (inputs as? [[String: Any]])?.map { input -> [String: Any] in
                guard let name = input["name"] as? String, let value = defaults[path + [name]] else {
                    return input
                }
                var input = input
                input["defaultValue"] = value.text
                if value.isRequiredType {
                    input["type"] = ["kind": "NON_NULL", "name": NSNull(), "ofType": input["type"] ?? NSNull()]
                }
                return input
            }
        }
        schema["types"] = (schema["types"] as? [[String: Any]])?.map { type -> [String: Any] in
            var type = type
            let path = [type["kind"] as? String ?? "", type["name"] as? String ?? ""]
            type["inputFields"] = restored(type["inputFields"], of: path)
            type["fields"] = (type["fields"] as? [[String: Any]])?.map { field -> [String: Any] in
                var field = field
                field["args"] = restored(field["args"], of: path + [field["name"] as? String ?? ""])
                return field
            }
            return type
        }
        var numbering = DirectiveNumbering()
        schema["directives"] = (schema["directives"] as? [[String: Any]])?.map { directive -> [String: Any] in
            var directive = directive
            directive["args"] = restored(directive["args"], of: numbering.path(toNext: directive["name"] as? String ?? ""))
            return directive
        }
        data["__schema"] = schema
        response["data"] = data
        return (try? JSONSerialization.data(withJSONObject: response)) ?? introspection
    }

    private static func isExtension(_ definition: any Definition) -> Bool {
        definition is TypeExtensionDefinition || definition is InterfaceExtensionDefinition || definition is InputObjectExtensionDefinition
    }

    /// GraphQLSwift keeps every definition of one directive, in order, so each is told apart by its place among them.
    private struct DirectiveNumbering {
        private var counts: [String: Int] = [:]

        mutating func path(toNext name: String) -> [String] {
            counts[name, default: 0] += 1
            return ["@", name, "\(counts[name, default: 0])"]
        }
    }

    /// Every argument and input field `definitions` declare, with what leads to it. A type's kind does too, since
    /// GraphQLSwift ignores an extension of another kind.
    private static func inputValues(in definitions: [any Definition]) -> [(path: [String], input: InputValueDefinition)] {
        func arguments(of fields: [FieldDefinition], on type: Name, _ kind: String) -> [(path: [String], input: InputValueDefinition)] {
            fields.flatMap { field in
                field.arguments.map { ([kind, type.value, field.name.value, $0.name.value], $0) }
            }
        }
        var numbering = DirectiveNumbering()
        return definitions.flatMap { definition -> [(path: [String], input: InputValueDefinition)] in
            switch definition {
            case let type as ObjectTypeDefinition:
                return arguments(of: type.fields, on: type.name, "OBJECT")
            case let type as TypeExtensionDefinition:
                return arguments(of: type.definition.fields, on: type.definition.name, "OBJECT")
            case let type as InterfaceTypeDefinition:
                return arguments(of: type.fields, on: type.name, "INTERFACE")
            case let type as InterfaceExtensionDefinition:
                return arguments(of: type.definition.fields, on: type.definition.name, "INTERFACE")
            case let type as InputObjectTypeDefinition:
                return type.fields.map { (["INPUT_OBJECT", type.name.value, $0.name.value], $0) }
            case let type as InputObjectExtensionDefinition:
                return type.definition.fields.map { (["INPUT_OBJECT", type.definition.name.value, $0.name.value], $0) }
            case let directive as DirectiveDefinition:
                let path = numbering.path(toNext: directive.name.value)
                return directive.arguments.map { (path + [$0.name.value], $0) }
            default:
                return []
            }
        }
    }

    /// `value` on one line.
    private static func text(of value: any Value) -> String {
        switch value {
        case let string as StringValue where string.block == true:
            (try? JSONSerialization.data(withJSONObject: string.value, options: [.fragmentsAllowed, .withoutEscapingSlashes]))
                .flatMap { String(data: $0, encoding: .utf8) } ?? "\"\""
        case let list as ListValue:
            "[" + list.values.map(text).joined(separator: ", ") + "]"
        case let object as ObjectValue:
            "{ " + object.fields.map { "\($0.name.value): \(text(of: $0.value))" }.joined(separator: ", ") + " }"
        default:
            GraphQL.print(ast: value)
        }
    }

    private static func token(before token: Token) -> Token? {
        var previous = token.prev
        while previous?.kind == .comment {
            previous = previous?.prev
        }
        return previous
    }

    /// The bracket that closes the one `first` opens, or `first` itself. A value's `loc` can't say, since GraphQLSwift
    /// works out where a list or object ends before it reads it.
    private static func closing(_ first: Token) -> Token {
        var last = first
        var depth = 0
        repeat {
            depth += [.openingBrace, .openingBracket].contains(last.kind) ? 1 : 0
            depth -= [.closingBrace, .closingBracket].contains(last.kind) ? 1 : 0
            guard depth > 0, let next = last.next else {
                break
            }
            last = next
        } while true
        return last
    }
}
