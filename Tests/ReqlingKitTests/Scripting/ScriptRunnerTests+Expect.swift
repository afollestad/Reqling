import Foundation
@testable import ReqlingKit
import XCTest

/// `rq.expect`'s assertions, and Postman's about a response. One that can't judge what it's given must fail, even after
/// `not`, since a check that quietly passes is worse than none.
extension ScriptRunnerTests {
    /// Each of `checks` run in a test of its own.
    private func outcomes(of checks: [String]) async -> [ScriptRun.Test] {
        let source = checks.enumerated().map { "rq.test(\"\($0.offset)\", () => { \($0.element) })" }.joined(separator: "\n")
        let run = await fixtures.run(ScriptFixtures.input(.preRequest, [source]))
        XCTAssertEqual(run.tests.count, checks.count)
        return run.tests
    }

    private func assertPass(_ checks: [String], line: UInt = #line) async {
        for (check, test) in zip(checks, await outcomes(of: checks)) where test.result != .passed {
            XCTFail("\(check): \(test.message ?? "")", line: line)
        }
    }

    private func assertFail(_ checks: [String], line: UInt = #line) async {
        for (check, test) in zip(checks, await outcomes(of: checks)) where test.result != .failed {
            XCTFail("\(check) should fail", line: line)
        }
    }

    func testExpectFailsPlainMismatches() async {
        await assertFail([
            "rq.expect(5).to.be.above(5)",
            "rq.expect(5).to.be.below(5)",
            "rq.expect({}).to.be.instanceOf(Array)",
            "rq.expect({ a: 1 }).to.eql({ a: 1, b: 2 })",
            "rq.expect([1, 2]).to.have.members([1])",
            "rq.expect({ a: 1, b: 2 }).to.have.keys('a')"
        ])
    }

    func testExpectFailsWhatItCannotCompare() async {
        await assertFail([
            "rq.expect(null).to.be.at.least(0)",
            "rq.expect('10').to.be.above(9)",
            "rq.expect(5).to.be.below(new Date())",
            "rq.expect(null).to.be.within(0, 1)",
            "rq.expect(null).to.be.closeTo(0, 1)",
            "rq.expect(null).to.have.string('null')",
            "rq.expect(new Set([1])).to.eql(new Set([2]))",
            "rq.expect(new Map([['a', 1]])).to.eql(new Map([['a', 2]]))",
            "rq.expect(new Uint8Array([1]).buffer).to.eql(new Uint8Array([2]).buffer)",
            "rq.expect(/a/).to.eql(/b/)",
            "rq.expect(new Error('a')).to.eql(new Error('b'))",
            "rq.expect(new Number(1)).to.eql(new Number(2))",
            "rq.expect(new Date(1)).to.eql(new Date(2))",
            "if (typeof Temporal === 'object') { rq.expect(Temporal.Duration.from('PT1S')).to.eql(Temporal.Duration.from('PT2S')) } else { throw 1 }",
            "rq.expect([1, 2]).to.have.members([1, 1])",
            "rq.expect(null).to.have.members([])",
            "rq.expect({ a: 1, b: 2 }).to.have.keys('a', 'a')",
            "rq.expect({}).to.have.keys()",
            "rq.expect(null).to.not.have.keys('a')",
            "rq.expect({ a: 1 }).to.not.have.keys({ a: 2 })",
            "rq.expect({ 1: 'a' }).to.not.have.keys(1)",
            "rq.expect(new Set(['a'])).to.not.have.keys('a')",
            "rq.expect({ a: 1 }).to.include({ b: undefined })",
            "rq.expect(new Map([['a', 1]])).to.include('a')",
            "rq.expect(new Set([[1]])).to.not.deep.include([1])",
            "rq.expect(new Map()).to.be.an('object')",
            "rq.expect('x').to.match(undefined)",
            "rq.expect('x').to.match('')",
            "rq.expect('x').to.match(new RegExp(undefined))",
            "rq.expect([1, 2]).to.not.have.lengthOf('2')",
            "rq.expect([]).to.have.lengthOf(null)",
            "rq.expect(new Array(3)).to.eql([])",
            "rq.expect(new Map([['a', 1]]).keys()).to.eql(new Map([['b', 1]]).keys())",
            "rq.expect('a').to.not.be.a(undefined)",
            "rq.expect('undefined').to.include(undefined)",
            "rq.expect('a').to.not.include({})",
            "rq.expect('null').to.have.string(null)",
            "rq.expect('a').to.not.be.oneOf('a')",
            "rq.expect('a').to.not.satisfy(undefined)",
            "rq.expect('a').to.not.be.instanceOf('String')",
            "rq.expect('ab').to.not.have.members(['a'])",
            "rq.expect(new DataView(new Uint8Array([1]).buffer)).to.eql(new DataView(new Uint8Array([2]).buffer))",
            "const x = { c: 1 }, y = { c: 2 }; rq.expect(new Set([{ p: x }, { p: x }])).to.eql(new Set([{ p: y }, { p: y }]))"
        ])
    }

    /// Each of these holds when judged by converting, comparing, or counting what's there.
    func testExpectRefusesWhatOnlySeemsToHold() async {
        await assertFail([
            "rq.expect(new Date(undefined)).to.not.be.below(new Date())",
            "rq.expect(NaN).to.not.be.within(1, 5)",
            "rq.expect(5).to.not.be.above(Number(undefined))",
            "rq.expect(5).to.not.be.closeTo(5, NaN)",
            "rq.expect(NaN).to.not.equal(NaN)",
            "rq.expect([NaN]).to.not.include(NaN)",
            "rq.expect(NaN).to.not.be.oneOf([NaN])",
            "rq.expect(undefined).to.match(/^\\w+$/)",
            "rq.expect(undefined).to.not.match(/error/)",
            "rq.expect(null).to.match(/null/)",
            "rq.expect({}).to.match(/object/)",
            "rq.expect('{\"error\":1}').to.not.have.property('error')",
            "rq.expect('{\"error\":1}').to.not.have.own.property('error')",
            "rq.expect('{\"error\":{\"code\":1}}').to.not.have.nested.property('error.code')",
            "rq.expect({ data: '{\"error\":1}' }).to.not.have.nested.property('data.error')",
            "rq.expect({ id: 1, password: 'p' }).to.have.property('id', 1).and.not.have.property('password')",
            "rq.expect({ a: 1 }).to.not.have.keys(undefined)",
            "rq.expect({ a: 1 }).to.not.have.keys(new Set(['a']))",
            "rq.expect(5).to.not.have.keys('a')",
            "rq.expect(new ArrayBuffer(8)).to.be.empty",
            "rq.expect(new Error('x')).to.have.lengthOf(0)",
            "rq.expect(null).to.not.have.lengthOf(0)",
            "rq.expect([]).to.not.have.lengthOf(null)",
            "rq.expect([]).to.have.lengthOf('')",
            "rq.expect(undefined).to.not.be.empty",
            "rq.expect({ a: 1 }).to.not.include('b')",
            "rq.expect({ a: 1 }).to.include(new Map([['b', 2]]))",
            "rq.expect(() => { throw new Error('bad') }).to.throw(undefined)",
            "rq.expect(() => { throw new Error('bad') }).to.throw(Error, undefined)",
            "rq.expect(() => { throw new Error('bad') }).to.throw(new RegExp(undefined))"
        ])
    }

    func testExpectRefusesPromisesAndUncalledFunctions() async {
        await assertFail([
            "rq.expect(rq.test).to.not.match(/error/)",
            "rq.expect('a').to.not.include(rq.test)",
            "rq.expect('a').to.satisfy(async () => false)",
            "rq.expect(Promise.resolve({ a: 1 })).to.not.have.keys('a')",
            "rq.expect(Promise.resolve({ a: 1 })).to.not.include({ a: 1 })",
            "rq.expect(Promise.resolve({ a: 1 })).to.not.have.property('a')",
            "const response = { json: () => ({ error: 1 }) }; rq.expect(response.json).to.not.have.property('error')",
            "const response = { json: () => ({ error: 1 }) }; rq.expect(response.json).to.have.property('name')",
            "rq.expect(rq.test).to.not.have.keys('a')",
            "rq.expect({ a: Promise.resolve({ b: 1 }) }).to.not.have.nested.property('a.b')",
            "rq.expect(Promise.resolve([1])).to.be.empty",
            "rq.expect(Promise.resolve(undefined)).to.exist",
            "rq.expect(Promise.resolve('a')).to.not.equal('a')",
            "rq.expect('a').to.not.equal(Promise.resolve('a'))",
            "rq.expect('a').to.not.eql(Promise.resolve('a'))",
            "rq.expect(['a'].map(async (item) => item)).to.not.include('a')",
            "rq.expect([Promise.resolve('a')]).to.not.eql(['a'])",
            "rq.expect({ a: Promise.resolve(1) }).to.not.have.property('a', 1)",
            "const response = { text: () => 'a' }; rq.expect(response.text).to.not.equal('a')",
            "const response = { text: () => 'a' }; rq.expect({ a: response.text }).to.not.eql({ a: 'a' })",
            "const isExpired = () => true; rq.expect(isExpired).to.not.be.true",
            "const isExpired = () => false; rq.expect(isExpired).to.not.be.false",
            "const total = () => NaN; rq.expect(total).to.not.be.NaN",
            "rq.expect(Promise.resolve([1])).to.not.be.an('array')",
            "rq.expect(Promise.resolve(new Error('bad'))).to.not.be.instanceOf(Error)",
            "const response = { json: () => [1] }; rq.expect(response.json).to.not.be.an('array')",
            "rq.expect(async () => { throw new Error('bad') }).to.not.throw()"
        ])
    }

    func testExpectFailsPathsErrorsAndChainsThatDontHold() async {
        await assertFail([
            "rq.expect(() => { throw new Error('bad') }).to.throw(Error, 'worse')",
            "rq.expect(() => { throw new Error('bad') }).to.not.throw(Error, /bad/)",
            "rq.expect(() => { throw 1 }).to.not.throw({ message: 'bad' })",
            "rq.expect(() => { throw new Error('bad') }).to.throw(new Error('bad'))",
            "rq.expect(5).to.throw()",
            "rq.expect(Object.create({ a: 1 })).to.have.own.property('a')",
            "rq.expect({ a: { b: [7] } }).to.not.have.nested.property('a.b[0]')",
            "rq.expect({ a: { b: [7] } }).to.not.nested.include({ 'a.b[0]': 7 })",
            "rq.expect({ a: 1 }).to.not.have.nested.property('a..b')",
            "rq.expect({ a: 1 }).to.not.have.own.nested.property('b')",
            "rq.expect(null).to.not.have.property('a')",
            "rq.expect(5).to.not.equal(1).and.not.equal(5)",
            "rq.expect([]).to.be.an.object",
            "rq.expect({ a: 1 }).to.have.property('a', 1).and.not.equal(1)",
            "const kept = rq.expect({ a: 1, b: 2 }); kept.to.have.property('a', 1); kept.to.not.have.property('b')",
            "const kept = rq.expect(5); kept.to.not.equal(1); kept.to.equal(1)",
            "rq.expect(() => { throw new Error('bad') }).to.not.throw('bad', 'a note')",
            "rq.expect(() => { throw new Error('bad') }).to.not.throw(/bad/, 'a note')",
            "rq.expect(() => { throw { message: 'bad' } }).to.not.throw('bad')",
            "rq.expect(() => { throw Object.assign(new Error(), { code: 1 }) }).to.throw().and.not.have.property('code')",
            "rq.expect({ a: 1 }).to.have.nested.property('')",
            "rq.expect({ a: 1 }).to.not.have.property(undefined)",
            "rq.expect({ a: 1 }).to.not.have.property({ a: 1 })",
            "rq.expect({ a: 1 }).to.not.have.nested.property(Symbol('a'))"
        ])
    }

    func testExpectPassesWhatHolds() async {
        await assertPass([
            "rq.expect(new Date(2)).to.be.above(new Date(1))",
            "rq.expect(2).to.be.at.least(2).and.at.most(2).and.within(2, 3).and.within(1, 2)",
            "rq.expect(new Set([1, { a: 1 }])).to.eql(new Set([{ a: 1 }, 1]))",
            "rq.expect(new Set([{ a: { c: 1 } }, { a: { c: 2 } }])).to.eql(new Set([{ a: { c: 2 } }, { a: { c: 1 } }]))",
            "rq.expect(new Map([['a', [1]], ['b', 2]])).to.eql(new Map([['b', 2], ['a', [1]]]))",
            "rq.expect(new Uint8Array([1, 2])).to.eql(new Uint8Array([1, 2]))",
            "rq.expect(/a/g).to.eql(/a/g)",
            "rq.expect(new Error('a')).to.eql(new Error('a'))",
            "rq.expect([1, 1, 2]).to.have.members([1, 2, 1])",
            "rq.expect([{ a: 1 }]).to.have.deep.members([{ a: 1 }])",
            "rq.expect({ a: 1, b: 2 }).to.have.keys({ a: 0, b: 0 })",
            "rq.expect(new Map([['a', 1]])).to.have.keys('a')",
            "rq.expect(() => { throw new TypeError('bad input') }).to.throw(TypeError, /input/)",
            "rq.expect(() => { throw new Error('bad') }).to.not.throw(Error, 'worse')",
            "rq.expect({ a: { b: [7] } }).to.have.nested.property('a.b[0]', 7)",
            "rq.expect({ user: null }).to.not.have.nested.property('user.password')",
            "rq.expect({ 'x.y': { 'z': 1 } }).to.have.nested.property('x\\\\.y[\"z\"]', 1)",
            "rq.expect({ a: { b: 7 }, c: 1 }).to.nested.include({ 'a.b': 7 })",
            "rq.expect(new Map([['a', 1]])).to.include(1)",
            "rq.expect(new Error('a')).to.be.an('error')",
            "rq.expect(5).to.not.equal(1).and.not.equal(2)",
            "rq.expect([]).to.not.be.a('string').and.not.instanceOf(Date).and.not.be.true",
            "const kept = rq.expect({ a: 1, b: 2 }); kept.to.have.property('a', 1); kept.to.have.property('b', 2)",
            "const kept = rq.expect(5); kept.to.not.equal(1); kept.to.equal(5)",
            "rq.expect(() => { throw new Error('bad') }).to.throw('bad', 'a note')",
            "rq.expect(() => { throw Object.assign(new Error(), { code: 1 }) }).to.throw(Error).with.property('code', 1)",
            "rq.expect({}).to.not.have.property('a').and.exist",
            "rq.expect([1, 2]).to.have.lengthOf('2')",
            "rq.expect('a1'.match(/(?<letter>a)/).groups).to.eql({ letter: 'a' })",
            "rq.expect('a1'.match(/(a)1/)).to.eql(['a1', 'a'])",
            "rq.expect(new Set([NaN])).to.include(NaN)",
            "rq.expect(new Map([['a', NaN]])).to.include(NaN)",
            "rq.expect('a1').to.include(1)",
            "rq.expect({ 1: 'a' }).to.have.property(1, 'a')",
            "rq.expect('abc').to.have.property('length', 3)",
            "const s = Symbol('a'); rq.expect({ [s]: 1 }).to.have.property(s, 1)",
            "const late = /late/g; late.test('late'); rq.expect(() => { throw new Error('late') }).to.throw(late)",
            "const late = /late/g; late.test('late'); rq.expect('late').to.match(late)",
            "rq.expect(200).to.match(/^2/)",
            "rq.expect([NaN, 1]).to.include(NaN)",
            "rq.expect(new Uint8Array(2)).to.have.lengthOf(2)",
            "rq.expect(new ArrayBuffer(8)).to.have.lengthOf(8)",
            "const error = new Error('bad'); rq.expect(() => { throw error }).to.throw(error)",
            "const a = {}, b = {}; a.me = a; b.me = b; rq.expect(a).to.eql(b)",
            "let reads = 0; rq.expect({ get a() { reads += 1; return 1 } }).to.exist; rq.expect(reads).to.equal(0)"
        ])
    }

    func testExpectTakesPromisesAndFunctionsAsWhatTheyAre() async {
        await assertPass([
            "rq.expect(Promise.resolve(1)).to.be.a('promise').and.be.instanceOf(Promise)",
            "const items = [Promise.resolve(1)]; rq.expect(items).to.include(items[0]).and.eql([items[0]])",
            "rq.expect(rq.test).to.equal(rq.test).and.not.equal(undefined).and.not.eql(null)"
        ])
    }

    func testExpectSaysWhatItGotAndKeepsItsLabel() async {
        let checks = [
            ("rq.expect(undefined, 'total').to.be.above(0)", "total: expected undefined to be a number or a date"),
            ("rq.expect({}, 'user').to.have.nested.property('')", "user: expected \"\" to be a path such as \"a.b[0]\""),
            ("rq.expect(NaN).to.be.above(5)", "expected NaN to be a number or a date"),
            ("rq.expect(/a/).to.eql(/b/g)", "expected /a/ to deeply equal /b/g"),
            ("rq.expect(new Set()).to.eql(new Map())", "expected Set [] to deeply equal Map []"),
            ("rq.expect(new Uint8Array([1, 2])).to.eql(new Uint8Array([3]).buffer)", "expected Uint8Array [1,2] to deeply equal ArrayBuffer [3]"),
            ("rq.expect(() => { throw 'late' }).to.throw(/bad/)", "expected the function to throw /bad/, but it threw \"late\""),
            ("rq.expect(() => { throw 'late' }).to.not.throw()", "expected the function to not throw, but it threw \"late\""),
            ("rq.expect(new Date(NaN)).to.equal(1)", "expected Invalid Date to equal 1"),
            ("rq.expect([new Set([1]), /a/, NaN, new Error('b')]).to.equal(1)", """
            expected [
              "Set [1]",
              "/a/",
              "NaN",
              "Error: b"
            ] to equal 1
            """),
            ("const node = { kids: new Set() }; node.kids.add({ node }); rq.expect(node).to.equal(1)", #"""
            expected {
              "kids": "Set [{\"node\": {\"kids\": \"[Circular]\"}}]"
            } to equal 1
            """#),
            ("rq.expect(new Set(['a'.repeat(300)])).to.equal(1)", "expected Set [\"\(String(repeating: "a", count: 193))… to equal 1"),
            ("rq.expect(Promise.resolve(1)).to.be.empty", "expected a value, but got a promise; await it first"),
            ("rq.expect(Promise.resolve(1)).to.be.a('string')", "expected Promise to be a string"),
            ("rq.expect(1, 'count').to.eql(Promise.resolve(1))", "count: expected a value, but got a promise; await it first"),
            ("rq.expect(1).to.equal(() => 1)", "expected a value, but got a function; call it first"),
            ("rq.expect({ a: 1 }).to.include('a')", "expected \"a\" to be an object, to look for its properties in {\n  \"a\": 1\n}"),
            ("rq.expect(1, 'count').to.be.oneOf(1)", "count: expected 1 to be an array"),
            ("rq.expect(1, 'count').to.be.a(undefined)", "count: expected undefined to be the name of a type, such as \"array\""),
            ("rq.expect(1, 'count').to.satisfy(1)", "count: expected 1 to be a function"),
            ("rq.expect(1, 'count').to.be.instanceOf(1)", "count: expected 1 to be a constructor"),
            ("rq.expect(1, 'count').to.be.teapot", "count: expect(…).teapot is not supported in Reqling scripts."),
            ("rq.expect(1, 'count').to.be.a.teapot", "count: expect(…).a.teapot is not supported in Reqling scripts.")
        ]
        let results = await outcomes(of: checks.map(\.0))

        XCTAssertEqual(results.map(\.message), checks.map(\.1))
    }

    func testPostmansStatusNamesHoldForTheirStatusesOnly() async throws {
        let held = [
            101: "info", 200: "ok success", 202: "ok success accepted", 204: "ok success withoutContent", 302: "redirection",
            400: "clientError error badRequest", 401: "clientError error unauthorised unauthorized", 403: "clientError error forbidden",
            404: "clientError error notFound", 406: "clientError error notAcceptable", 418: "clientError error",
            429: "clientError error rateLimited", 503: "serverError error"
        ]
        // The names the editor knows, so one the runtime lacks throws here for every status.
        let known = try XCTUnwrap(ScriptAPICatalog.standard.type("PostmanBe")).members.map(\.name).filter { !["json", "withBody"].contains($0) }
        XCTAssertEqual(Set(held.values.flatMap { $0.split(separator: " ").map(String.init) }), Set(known))
        let script = """
        const names = "\(known.joined(separator: " "))".split(" ")
        const passing = (check) => names.filter((name) => { try { check(name); return true } catch (error) { return false } })
        console.log(passing((name) => pm.response.to.be[name]).join(" "))
        const refuted = passing((name) => pm.response.to.not.be[name])
        console.log(names.filter((name) => !refuted.includes(name)).join(" "))
        """
        for (status, names) in held {
            let run = await fixtures.run(ScriptFixtures.input(.postResponse, [script], response: httpResponse(Data(), code: status)), blobs: [Data()])

            let expected = Set(names.split(separator: " "))
            XCTAssertEqual(run.console.map { Set($0.split(separator: " ")) }, [expected, expected], "\(status)")
        }
    }

    func testPostmansResponseAssertionsChainAndRefuseOtherNames() async {
        let passing = [
            "to.be.ok.and.have.status(200)", "to.have.status(200).and.not.have.status(404)", "to.have.property('code', 200)",
            "to.not.be.error.and.not.be.info", "to.be.json", "to.be.withBody", "to.have.statusCode('200')",
            "to.have.property('to').and.ok", "to.be.status(200)", "to.have.success", "to.withBody", "to.have.header('Content-Type')", "to.have.body()"
        ]
        let failing = [
            "to.be.ok.and.have.status(404)", "to.not.be.ok", "to.be.teapot", "to.not.be.teapot", "to.not.have.jsonSchema({})",
            "to.not.have.statusReason('OK')", "to.have.status.teapot", "to.have.property('code').and.status(200)", "to.not.be.withBody",
            "to.have.statusCode(404)", "to.not.have.statusCode(undefined)", "to.not.have.statusCode(null)", "to.not.have.status(undefined)",
            "to.not.have.header(undefined)", "to.have.header('Content-Type', undefined)", "to.have.body(undefined)",
            "to.not.be.json", "to.have.status('Created')", "to.have.header('X-No')", "to.have.header('Content-Type', 'text/html')",
            "to.have.body('zz')", "to.have.jsonBody('nope')"
        ]
        let body = Data("{}".utf8)

        for subject in ["pm.response", "pm.expect(pm.response)"] {
            let source = (passing + failing).map { "pm.test(\"\", () => { \(subject).\($0) })" }.joined(separator: "\n")
            let run = await fixtures.run(ScriptFixtures.input(.postResponse, [source], response: httpResponse(body)), blobs: [body])

            XCTAssertEqual(run.tests.map(\.result), passing.map { _ in .passed } + failing.map { _ in .failed }, subject)
        }
    }

    /// As Postman's does, a response is judged by its status rather than for being there.
    func testExpectingAPostmanResponseJudgesItsStatus() async {
        let source = """
        pm.test("", () => { pm.expect(pm.response, "users").to.be.ok })
        pm.test("", () => { pm.expect(pm.response, "users").to.have.status(undefined) })
        pm.test("", () => { pm.expect(pm.response, "users").to.have.statusCode(undefined) })
        pm.test("", () => { pm.expect(pm.response, "users").to.have.header(undefined) })
        pm.test("", () => { pm.expect(pm.response, "users").to.have.header("X-Id", undefined) })
        pm.test("", () => { pm.expect(pm.response, "users").to.have.body(undefined) })
        pm.test("", () => { pm.expect(pm.response).to.be.teapot })
        pm.test("", () => { pm.expect(pm.response).to.exist })
        pm.test("", () => { pm.expect(pm.response.code).to.be.ok })
        """

        let run = await fixtures.run(ScriptFixtures.input(.postResponse, [source], response: httpResponse(Data(), code: 500)), blobs: [Data()])

        XCTAssertEqual(run.tests.map(\.message), [
            "users: expected a 2xx response but got 500",
            "users: status takes a status code or a reason phrase, not undefined",
            "users: statusCode takes a status code, not undefined",
            "users: header takes a header's name, not undefined",
            "users: header X-Id has no value to compare with",
            "users: body has nothing to compare with",
            "expect(…).teapot is not supported in Reqling scripts.",
            nil,
            nil
        ])
    }

    func testPostmansRefusalsNameWhatTheyAreAbout() async {
        let source = ["to.be.withBody", "to.be.teapot", "to.have.property('code').and.status(200)"]
            .map { "pm.test(\"\", () => { pm.response.\($0) })" }.joined(separator: "\n")

        let run = await fixtures.run(ScriptFixtures.input(.postResponse, [source], response: httpResponse(Data())), blobs: [Data()])

        XCTAssertEqual(run.tests.map(\.message), [
            "expected the response to have a body",
            "pm.response.to.teapot is not supported in Reqling scripts.",
            "expect(…).status is not supported in Reqling scripts."
        ])
    }
}
