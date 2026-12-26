import Foundation
import ReqlingScriptProtocol

extension HelperScriptRunner {
    /// How long one launch may spend on all the scripts it's given, which normally takes milliseconds. JavaScriptCore can
    /// take twice as long to parse a script for each bracket left open, so a few dozen would keep it busy for years.
    static let syntaxTimeLimit: Duration = .seconds(5)

    /// Without a helper it finds none; a run is what says that the helper is missing.
    public func syntaxErrors(in sources: [String]) async -> [ScriptSyntaxError?] {
        var errors = [ScriptSyntaxError?](repeating: nil, count: sources.count)
        let written = sources.indices.filter { !sources[$0].allSatisfy(\.isWhitespace) }
        guard !written.isEmpty, !Task.isCancelled, let executable, let header = try? JSONEncoder().encode(written.map { sources[$0] }),
              let launch = try? ScriptLaunch(executable: executable, arguments: [ScriptSyntaxCheck.argument]) else {
            return errors
        }
        launch.input.write(frame: header)
        let results = launch.read(ScriptSyntaxCheck.Result.self)
        let sleep = self.sleep
        let deadline = Task {
            if (try? await sleep(Self.syntaxTimeLimit)) != nil {
                launch.process.kill(.timedOut)
            }
        }
        return await withTaskCancellationHandler {
            var unchecked = written[...]
            for await result in results {
                if let index = unchecked.popFirst(), let message = result.error {
                    errors[index] = ScriptSyntaxError(message: message, line: result.line, in: sources[index])
                }
            }
            await launch.finished()
            deadline.cancel()
            launch.input.close()
            for index in unchecked {
                let message = index == unchecked.first ? Self.unfinishedMessage : Self.uncheckedMessage
                errors[index] = ScriptSyntaxError(message: message, line: 1, in: sources[index])
            }
            return errors
        } onCancel: {
            launch.process.kill(.cancelled)
        }
    }

    static let unfinishedMessage = "Reqling couldn't finish checking this script's syntax. Look for brackets that are never closed."
    static let uncheckedMessage = "Reqling didn't check this script's syntax, since it couldn't finish checking another script's."
}
