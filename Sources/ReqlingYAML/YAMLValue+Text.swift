import Foundation
@_implementationOnly import Yams

/// A value written back out: as block-style YAML for a response's Pretty view and an imported body, and as compact
/// JSON, in member order, for the trees that index JSON.
extension YAMLValue {
    /// Two-space block YAML. A string that would read back as something else (`"true"`, `"1.0"`, `""`) is
    /// double-quoted and a multi-line one written as a literal block. One too large for that (`YAML.text`) is written as
    /// compact JSON, which is YAML too.
    public func yamlText() -> String {
        YAML.text([self]) ?? jsonText()
    }

    /// Compact JSON with members in order and non-ASCII characters as they are, never as `\u` escapes.
    public func jsonText() -> String {
        jsonText(stoppingPast: .max)
    }

    /// The same, cut off once it passes `limit` bytes, for a caller that refuses a longer one.
    func jsonText(stoppingPast limit: Int) -> String {
        var output = ""
        writeJSON(to: &output, stoppingPast: limit)
        return output
    }

    private func writeJSON(to output: inout String, stoppingPast limit: Int) {
        switch self {
        case .null: output += "null"
        case .bool(let value): output += value ? "true" : "false"
        case .number(let text): output += text
        case .string(let text): Self.writeJSONString(text, to: &output)
        case .array(let values):
            output += "["
            for (index, value) in values.enumerated() {
                guard output.utf8.count <= limit else {
                    return
                }
                if index > 0 {
                    output += ","
                }
                value.writeJSON(to: &output, stoppingPast: limit)
            }
            output += "]"
        case .object(let members):
            output += "{"
            for (index, member) in members.enumerated() {
                guard output.utf8.count <= limit else {
                    return
                }
                if index > 0 {
                    output += ","
                }
                Self.writeJSONString(member.key, to: &output)
                output += ":"
                member.value.writeJSON(to: &output, stoppingPast: limit)
            }
            output += "}"
        }
    }

    private static func writeJSONString(_ text: String, to output: inout String) {
        output += "\""
        for scalar in text.unicodeScalars {
            switch scalar {
            case "\"": output += "\\\""
            case "\\": output += "\\\\"
            case "\n": output += "\\n"
            case "\r": output += "\\r"
            case "\t": output += "\\t"
            case _ where scalar.value < 0x20: output += (scalar.value < 0x10 ? "\\u000" : "\\u00") + String(scalar.value, radix: 16, uppercase: true)
            default: output.unicodeScalars.append(scalar)
            }
        }
        output += "\""
    }

    /// Takes about what writing this as block YAML costs from `budget`: 32 bytes for its node, and its text, not counting
    /// what escapes add, with two spaces a level before each line. Stops once that's below zero.
    func spendWriting(at depth: Int, from budget: inout Int) {
        budget -= 32 + 2 * depth
        switch self {
        case .null, .bool: break
        case .number(let text): budget -= text.utf8.count
        case .string(let text): Self.spendWriting(text, at: depth, from: &budget)
        case .array(let values):
            for value in values where budget >= 0 {
                value.spendWriting(at: depth + 1, from: &budget)
            }
        case .object(let members):
            for member in members where budget >= 0 {
                Self.spendWriting(member.key, at: depth, from: &budget)
                member.value.spendWriting(at: depth + 1, from: &budget)
            }
        }
    }

    private static func spendWriting(_ text: String, at depth: Int, from budget: inout Int) {
        budget -= text.utf8.count
        if budget >= 0 {
            budget -= 2 * depth * text.unicodeScalars.count { ["\n", "\r", "\u{85}", "\u{2028}", "\u{2029}"].contains($0) }
        }
    }

    var node: Node {
        switch self {
        case .null: Node("null", .implicit, .plain)
        case .bool(let value): Node(value ? "true" : "false", .implicit, .plain)
        case .number(let text): Node(text, .implicit, .plain)
        case .string(let text): Node(text, .implicit, Self.style(for: text))
        case .array(let values): Node(values.map(\.node), Tag(.seq))
        case .object(let members): Node(members.map { (Node($0.key, .implicit, Self.style(for: $0.key)), $0.value.node) }, Tag(.map))
        }
    }

    private static func style(for text: String) -> Node.Scalar.Style {
        if text.utf8.contains(UInt8(ascii: "\n")) {
            return .literal
        }
        return YAMLScalars.needsQuotes(text) ? .doubleQuoted : .any
    }
}

extension YAML {
    /// The documents as one stream: a lone document as is, and several each after a `---`. `nil` when that would pass
    /// about 4 MB and 16 bytes for each of the `sourceSize` they were read from, as a few KB of aliases can.
    public static func text(_ documents: [YAMLValue], sourceSize: Int = 0) -> String? {
        var budget = 4 * 1024 * 1024 + 16 * sourceSize
        for document in documents where budget >= 0 {
            document.spendWriting(at: 0, from: &budget)
        }
        guard budget >= 0 else {
            return nil
        }
        let text = try? serialize(
            nodes: documents.map(\.node),
            indent: 2,
            width: -1,
            allowUnicode: true,
            explicitStart: documents.count > 1
        )
        // JSON is YAML, so a value libyaml can't emit still reads back the same.
        return text ?? documents.map { $0.jsonText() }.joined(separator: "\n---\n")
    }
}
