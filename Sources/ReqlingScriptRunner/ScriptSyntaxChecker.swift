import Foundation
import JavaScriptCore
import ReqlingScriptProtocol

/// Finds each script's syntax error as a phase would meet it, by parsing it inside `ScriptWrapper`, so top-level `await`
/// and `return` parse as they run.
enum ScriptSyntaxChecker {
    /// Answers `ScriptSyntaxCheck`; false when there is no context to parse with.
    static func run(_ sources: [String], events: EventWriter) -> Bool {
        guard let context = JSContext() else {
            return false
        }
        for source in sources {
            events.write(check(source, in: context))
        }
        return true
    }

    private static func check(_ source: String, in context: JSContext) -> ScriptSyntaxCheck.Result {
        let script = JSStringCreateWithCFString(ScriptWrapper.wrap(source) as CFString)
        defer { JSStringRelease(script) }
        var exception: JSValueRef?
        guard !JSCheckScriptSyntax(context.jsGlobalContextRef, script, nil, 1, &exception), let exception,
              let value = JSValue(jsValueRef: exception, in: context) else {
            return ScriptSyntaxCheck.Result(error: nil)
        }
        return ScriptSyntaxCheck.Result(error: value.toString() ?? "SyntaxError", line: Int(value.forProperty("line")?.toInt32() ?? 1))
    }
}
