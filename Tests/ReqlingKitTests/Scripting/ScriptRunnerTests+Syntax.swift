import Foundation
@testable import ReqlingKit
import ReqlingScriptProtocol
import XCTest

/// Checking scripts' syntax without running them.
extension ScriptRunnerTests {
    /// JavaScriptCore takes twice as long to parse this for each bracket, so it would never finish.
    private static let endless = String(repeating: "[", count: 60)

    func testScriptsAreParsedAsTheyRun() async throws {
        let errors = await fixtures.runner.syntaxErrors(in: [
            "const a = await Promise.resolve(1)\nif (a) return",
            "rq.test(\"x\", () => {\n  rq.expect(1)\n",
            " \n",
            "const a = 1\nconst = 2"
        ])

        XCTAssertEqual(errors.count, 4)
        XCTAssertNil(errors[0], "Top-level await and return parse")
        XCTAssertTrue(errors[1]?.message.hasPrefix("SyntaxError") ?? false, errors[1]?.message ?? "")
        XCTAssertNil(errors[2])
        XCTAssertEqual(errors[3]?.line, 2)
        XCTAssertEqual(errors[3]?.range, NSRange(location: 12, length: 9), "Line 2 of the script, not of the wrapped text")
    }

    func testACheckThatNeverFinishesEndsAtItsTimeLimit() async throws {
        let runner = fixtures.runner
        async let checked = runner.syntaxErrors(in: ["", Self.endless, "const a = 1"])
        await fixtures.deadline.waitForWaiting(1)
        fixtures.deadline.wake()

        let errors = await checked
        XCTAssertEqual(errors.map { $0?.message }, [nil, HelperScriptRunner.unfinishedMessage, HelperScriptRunner.uncheckedMessage])
        XCTAssertEqual(errors[1]?.range, NSRange(location: 0, length: 60))
        XCTAssertEqual(fixtures.deadline.durations, [HelperScriptRunner.syntaxTimeLimit], "One launch checks them all")
    }

    /// The editor cancels a check when the script changes, and nothing else ends this one.
    func testACancelledCheckStops() async {
        let runner = fixtures.runner
        let check = Task { await runner.syntaxErrors(in: [Self.endless]) }
        await fixtures.deadline.waitForWaiting(1)
        check.cancel()

        _ = await check.value
        XCTAssertEqual(fixtures.deadline.durations.count, 1)
    }

    /// Its end can be read only once it has exited, and its input is closed only then.
    func testACancelledTaskStillWaitsForItsHelperToExit() async throws {
        let launch = try ScriptLaunch(executable: ScriptFixtures.helper, arguments: [ScriptSyntaxCheck.argument])
        launch.input.write(frame: try JSONEncoder().encode([Self.endless]))
        _ = launch.read(ScriptSyntaxCheck.Result.self)

        let termination = await Task {
            withUnsafeCurrentTask { $0?.cancel() }
            launch.process.kill(.cancelled)
            await launch.finished()
            return launch.process.termination
        }.value

        XCTAssertEqual(termination, .cancelled)
        launch.input.close()
    }

    /// Reqling closes the input early only by quitting or crashing, and nothing else ends this one.
    func testACheckEndsWhenReqlingGoesAway() async throws {
        let launch = try ScriptLaunch(executable: ScriptFixtures.helper, arguments: [ScriptSyntaxCheck.argument])
        launch.input.write(frame: try JSONEncoder().encode([Self.endless]))
        let results = launch.read(ScriptSyntaxCheck.Result.self)
        launch.input.close()

        await launch.finished()
        for await result in results {
            XCTFail("It can't have parsed that: \(result)")
        }
    }
}
