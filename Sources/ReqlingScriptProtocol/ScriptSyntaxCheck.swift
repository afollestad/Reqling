/// What a launch of the helper with `argument` does instead of running a phase: it parses scripts, running nothing, since
/// parsing alone can go on for good and only a process can be stopped. It reads one frame (`ScriptFraming`), a JSON array
/// of the scripts, and writes a `Result` for each, in order, as soon as it has it.
public enum ScriptSyntaxCheck {
    public static let argument = "--check-syntax"

    public struct Result: Hashable, Sendable, Codable {
        /// `nil` when the script parses.
        public var error: String?
        /// The error's line, from 1. JavaScriptCore doesn't name its column.
        public var line: Int

        public init(error: String?, line: Int = 1) {
            self.error = error
            self.line = line
        }
    }
}
