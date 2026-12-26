/// Bounds on what one phase may report. The helper enforces them as scripts run, and the app trims again, so a script
/// stuck in a loop of `console.log` or `set` can neither flood the pipe nor bloat the run history. A stream phase, which
/// may run for as long as its stream stays open, applies each to its top level and to each handler call on its own.
public struct ScriptLimits: Hashable, Sendable, Codable {
    public var consoleEntries = 1_000
    public var consoleEntryLength = 16 * 1_024
    public var tests = 1_000
    public var testNameLength = 1_024
    public var testMessageLength = 4 * 1_024
    /// Each of an error's name, message, and stack.
    public var errorTextLength = 4 * 1_024
    /// `set` and `unset` calls; past this, they throw.
    public var variableWrites = 10_000
    /// One variable's value, in UTF-16 units; a longer one throws.
    public var valueLength = 4 * 1_024 * 1_024
    public var requestChanges = 1_000
    /// Cookies set or removed; `clear()` counts each cookie it removes, and refuses before removing any past this.
    public var cookieWrites = 1_000
    /// A cookie's name and value together, in UTF-8 bytes, as browsers bound them.
    public var cookieLength = 4_096
    /// Messages `rq.send` sends.
    public var sends = 1_000
    /// One message `rq.send` sends, in bytes, as large as a WebSocket message Reqling sends may be.
    public var sendLength = 16 * 1_024 * 1_024
    /// Requests `rq.sendRequest` and `rq.runRequest` send.
    public var fetches = 100
    /// The body of one request `rq.sendRequest` sends, in bytes.
    public var fetchBodyLength = 16 * 1_024 * 1_024

    public static let standard = ScriptLimits()

    /// The most of a response body handed to a script, beyond which `rq.response.truncated` is true.
    public static let responseBodyLength = 64 * 1_024 * 1_024

    public init() {}

    /// At most `length` UTF-16 units of `text`, the ellipsis included, so trimming again changes nothing. Cut between
    /// scalars rather than characters, since one character can be as long as the text.
    public static func trimmed(_ text: String, to length: Int) -> String {
        guard text.utf16.count > length else {
            return text
        }
        let end = text.utf16.index(text.startIndex, offsetBy: max(length - 1, 0))
        return String(text.unicodeScalars[..<end]) + "…"
    }
}

extension ScriptRunnerEvent {
    /// The event with the script's own text in it, such as an error's message, cut to `limits`.
    public func trimmed(to limits: ScriptLimits) -> ScriptRunnerEvent {
        switch self {
        case .console(let level, let severity, let text):
            return .console(level: level, severity: severity, text: ScriptLimits.trimmed(text, to: limits.consoleEntryLength))
        case .test(let level, let name, let result, let message):
            return .test(
                level: level,
                name: ScriptLimits.trimmed(name, to: limits.testNameLength),
                result: result,
                message: message.map { ScriptLimits.trimmed($0, to: limits.testMessageLength) }
            )
        case .levelFailed(let level, var error):
            error.name = error.name.map { ScriptLimits.trimmed($0, to: limits.errorTextLength) }
            error.message = ScriptLimits.trimmed(error.message, to: limits.errorTextLength)
            error.stack = error.stack.map { ScriptLimits.trimmed($0, to: limits.errorTextLength) }
            return .levelFailed(level: level, error: error)
        default:
            return self
        }
    }
}
