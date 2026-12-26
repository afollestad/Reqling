import Foundation
@_implementationOnly import CYaml

struct YAMLEvent {
    enum Kind {
        case documentStart
        case scalar(String)
        case alias(String)
        case listStart
        case mappingStart
        /// The end of the innermost list or mapping.
        case end
        case streamEnd
    }

    let kind: Kind
    var anchor: String?
    /// A scalar's tag; `nil` when it's plain and has none, so its text decides its type.
    var tag: String?
    let line: Int
    let column: Int
}

/// A YAML stream as libyaml reads it, a step at a time. Yams, whose copy of libyaml this is, composes a whole document
/// from the same events before anything can look at it, with work that doubles for each level of a repeated key, so a
/// few hundred bytes can hang it.
final class YAMLEvents {
    // libyaml keeps pointers to both.
    private let parser = UnsafeMutablePointer<yaml_parser_t>.allocate(capacity: 1)
    private let text: UnsafeMutableBufferPointer<UInt8>

    init(_ text: String) throws(YAMLError) {
        self.text = .allocate(capacity: text.utf8.count)
        _ = self.text.initialize(from: text.utf8)
        parser.initialize(to: yaml_parser_t())
        yaml_parser_initialize(parser)
        yaml_parser_set_encoding(parser, YAML_UTF8_ENCODING)
        yaml_parser_set_input_string(parser, self.text.baseAddress, self.text.count)
        try checkTagDirectives()
        try checkBlanks()
    }

    deinit {
        yaml_parser_delete(parser)
        parser.deallocate()
        text.deallocate()
    }

    func next() throws(YAMLError) -> YAMLEvent {
        while true {
            var event = yaml_event_t()
            guard yaml_parser_parse(parser, &event) == 1 else {
                throw error()
            }
            defer { yaml_event_delete(&event) }
            if let read = Self.event(event) {
                return read
            }
        }
    }

    /// `nil` for an event that says nothing the others don't.
    private static func event(_ event: yaml_event_t) -> YAMLEvent? {
        let data = event.data
        let kind: YAMLEvent.Kind
        var anchor: UnsafeMutablePointer<yaml_char_t>?
        var tag: String?
        switch event.type {
        case YAML_DOCUMENT_START_EVENT:
            kind = .documentStart
        case YAML_SCALAR_EVENT:
            // The text can hold a zero, so it goes by its length.
            // swiftlint:disable:next optional_data_string_conversion
            kind = .scalar(String(decoding: UnsafeBufferPointer(start: data.scalar.value, count: data.scalar.length), as: UTF8.self))
            anchor = data.scalar.anchor
            tag = data.scalar.quoted_implicit == 1 ? YAMLScalars.stringTag : data.scalar.tag.map { String(cString: $0) }
        case YAML_ALIAS_EVENT:
            kind = .alias(String(cString: data.alias.anchor))
        case YAML_SEQUENCE_START_EVENT:
            kind = .listStart
            anchor = data.sequence_start.anchor
        case YAML_MAPPING_START_EVENT:
            kind = .mappingStart
            anchor = data.mapping_start.anchor
        case YAML_SEQUENCE_END_EVENT, YAML_MAPPING_END_EVENT:
            kind = .end
        case YAML_STREAM_END_EVENT, YAML_NO_EVENT:
            kind = .streamEnd
        default:
            return nil
        }
        let start = event.start_mark
        return YAMLEvent(kind: kind, anchor: anchor.map { String(cString: $0) }, tag: tag, line: start.line + 1, column: start.column + 1)
    }

    /// Refuses more than 100 `%TAG` lines before a document, or one longer than 200 bytes. libyaml compares each with all
    /// the others, then writes its prefix out for every node that uses it.
    private func checkTagDirectives() throws(YAMLError) {
        let lineBreaks = ["\n", "\r", "\u{85}", "\u{2028}", "\u{2029}"].map { Array($0.utf8) }
        var count = 0
        for (index, byte) in text.enumerated() where byte == UInt8(ascii: "%") || byte == UInt8(ascii: "-") {
            guard index == 0 || lineBreaks.contains(where: { text[..<index].suffix($0.count).elementsEqual($0) }) else {
                continue
            }
            let rest = text[index...]
            if rest.starts(with: "---".utf8) {
                count = 0
            } else if rest.starts(with: "%TAG".utf8) {
                count += 1
                // At the first break of any kind: a search for each in turn reads every long line several times over.
                let ends = rest.count <= 200 || rest.prefix(201).indices.contains { end in
                    lineBreaks.contains { text[end...].starts(with: $0) }
                }
                guard count <= 100, ends else {
                    throw YAMLError(message: "It defines too many tags, or one too long to read.", line: line(at: index))
                }
            }
        }
    }

    /// Refuses text whose longest run of blanks and line breaks, times how many runs it has, passes four billion. After
    /// each word or line of a value, libyaml clears a buffer as long as the longest run it has read there.
    private func checkBlanks() throws(YAMLError) {
        var (runs, longest, index) = (0, 0..<0, 0)
        while index < text.count {
            let start = index
            while let length = blankLength(at: index) {
                index += length
            }
            if index == start {
                index += 1
                continue
            }
            runs += 1
            if index - start > longest.count {
                longest = start..<index
            }
        }
        guard runs * longest.count <= 4_000_000_000 else {
            throw YAMLError(message: "It has too many blanks in a row to read.", line: line(at: longest.lowerBound))
        }
    }

    /// The bytes of the space, tab, or line break at `index`; `nil` when it's anything else.
    private func blankLength(at index: Int) -> Int? {
        guard index < text.count else {
            return nil
        }
        switch text[index] {
        case 0x20, 0x09, 0x0A, 0x0D: return 1
        case 0xC2 where text[index...].starts(with: "\u{85}".utf8): return 2
        case 0xE2 where text[index...].starts(with: "\u{2028}".utf8) || text[index...].starts(with: "\u{2029}".utf8): return 3
        default: return nil
        }
    }

    private func line(at offset: Int) -> Int {
        // swiftlint:disable:next optional_data_string_conversion
        String(decoding: text.prefix(offset), as: UTF8.self).count(where: \.isNewline) + 1
    }

    private func error() -> YAMLError {
        let parser = parser.pointee
        let problem = parser.problem.map { String(cString: $0) } ?? "it could not be read"
        if parser.error == YAML_READER_ERROR {
            return YAMLError(message: Self.sentence(problem), line: line(at: parser.problem_offset))
        }
        let context = parser.context.map { String(cString: $0) + ", " } ?? ""
        return YAMLError(
            message: Self.sentence(context + problem),
            line: parser.problem_mark.line + 1,
            column: parser.problem_mark.column + 1
        )
    }

    /// libyaml's lower-case phrase (`did not find expected key`) as a sentence.
    private static func sentence(_ phrase: String) -> String {
        "\(phrase.prefix(1).uppercased())\(phrase.dropFirst())."
    }
}
