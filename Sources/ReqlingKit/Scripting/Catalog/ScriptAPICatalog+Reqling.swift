import ReqlingScriptProtocol

/// `rq` and what it holds, apart from the response (`ScriptAPICatalog+Response.swift`).
extension ScriptAPICatalog {
    static let reqlingTypes: [ScriptType] = [
        ScriptType("Reqling", "Reqling's script API.", members: reqlingMembers),
        ScriptType("TestFunction", "Runs a named test.", members: [
            .method("skip", [ScriptParameter("name", .string, "The test's name, as results show it."),
                             ScriptParameter("callback", .function, "The test's body, which doesn't run.", isOptional: true)],
                    returns: .void, "Reports a test as skipped without running it.")
        ]),
        ScriptType("Info", "Where this script runs.", members: infoMembers),
        ScriptType("IterationData", "This iteration's row of a folder or project run's data file, as text. Empty otherwise.", members: [
            .method("get", [column], returns: .optional(.string), "The column's value in this row, or `undefined`."),
            .method("has", [column], returns: .boolean, "Whether this row has the column."),
            .method("toObject", returns: .object, "Every column of this row with its value.")
        ]),
        ScriptType("Execution", "What happens to this request, and what a folder or project run runs next.", members: [
            .method("skipRequest", returns: .void, "Doesn't send this request. The rest of the pre-request scripts still run.", phases: .pre),
            .method("setNextRequest", [ScriptParameter("request", .optional(.string), "A request's name or ID, or `null` to end the iteration.")],
                    returns: .void,
                    "In a folder or project run, runs the request with this name or ID next; `null` ends the iteration. "
                        + "Ignored when the request runs on its own.")
        ]),
        variableType("Environment", "The active environment's variables: its saved values, with current values over them.",
                     source: .environment, named: true),
        variableType("DefaultEnvironment", "The project's Default environment's variables.", source: .defaultEnvironment, named: true),
        variableType("Globals", "The Global environment's variables, which every project shares.", source: .globals, named: true),
        variableType("Variables", "Every variable as `{{name}}` resolves it; values set here last only for this run.", source: .all, named: false),
        ScriptType("Request", "The request as typed, `{{variables}}` unresolved.", members: requestMembers),
        rowsType("Rows", "Headers, query parameters, path variables, or metadata. Pre-request scripts can change them for this run.", mutable: true),
        rowsType("ReadonlyRows", "Headers, metadata, or trailers.", mutable: false),
        ScriptType("Row", "One header, query parameter, or metadata entry.", members: [
            .property("name", .string, "Its name."),
            .property("value", .string, "Its value, `{{variables}}` unresolved.")
        ]),
        ScriptType("RequestBody", "An HTTP request's body as typed.", members: [
            .property("mode", .string, "`none`, `raw`, `formData`, `urlEncoded`, `binary`, or `graphQL`."),
            .property("raw", .optional(.string), "The raw body's text."),
            .property("fields", .array(.named("Row")), "Form fields; a file field's value is its path."),
            .property("graphQL", .optional(.named("GraphQLBody")), "A GraphQL body's query, variables, and operation name.")
        ]),
        ScriptType("GraphQLBody", "A GraphQL body.", members: [
            .property("query", .string, "The query."),
            .property("variables", .string, "The variables, as JSON text."),
            .property("operationName", .optional(.string), "The operation to run, when the query has several.")
        ]),
        ScriptType("VariableOptions", "How `set` stores a variable's value.", members: [
            .property("secret", .boolean, "Keeps the value in the Keychain, and masks it wherever it would show.")
        ]),
        ScriptType("Crypto", "Hashes and HMACs. Output is hex unless `{ encoding: \"base64\" }`; input is UTF-8 text unless "
            + "`{ inputEncoding: \"hex\" | \"base64\" }`.", members: cryptoMembers),
        ScriptType("Expectation", "A Chai-style assertion: chain words such as `to`, `be`, and `have`, `.not`, `.deep`, and "
            + "assertions such as `equal`, `include`, and `property`.", isOpen: true, members: expectationMembers)
    ]

    /// `rq.test`'s, which `pm.test` shares.
    static let testParameters = [
        ScriptParameter("name", .string, "The test's name, as results show it."),
        ScriptParameter(
            "callback",
            .callback([ScriptParameter("done", .function, "Ends the test, failing it when given an error.", isOptional: true)]),
            "The test's body; the test fails when it throws or its promise rejects."
        )
    ]

    /// `rq.expect`'s, which `pm.expect` shares.
    static let expectParameters = [
        ScriptParameter("value", .any, "The value the assertion is about."),
        ScriptParameter("message", .string, "Leads the failure's message, to tell this assertion from others.", isOptional: true)
    ]

    /// A data row's column, which `rq.iterationData` and `pm.iterationData` read.
    static let column = ScriptParameter("name", .string, "The column's name: a CSV header, or a JSON row's key.")

    private static let reqlingMembers: [ScriptMember] = [
        .property("info", .named("Info"), "Where this script runs: its phase, level, request, and environment."),
        .property("environment", .named("Environment"), "The active environment's variables. A value set here is kept as a current value."),
        .property("defaultEnvironment", .named("DefaultEnvironment"), "The project's Default environment's variables."),
        .property("globals", .named("Globals"), "The Global environment's variables."),
        .property("variables", .named("Variables"), "Every variable as `{{name}}` resolves it; a value set here lasts for this run."),
        .property("iterationData", .named("IterationData"), "This iteration's row of a folder or project run's data file."),
        .property("execution", .named("Execution"), "Skips this request, or picks what a folder or project run runs next."),
        .property("request", .named("Request"), "The request as typed. Pre-request scripts can change its headers, query, and path variables."),
        .property("cookies", .named("RequestCookies"), "The project's cookies for this request's URL, or for any other through `for(…)`."),
        .property("response", .named("Response"), "What came back; in a stream script, what the stream opened with.", phases: .opened),
        .method("onEvent", [handler("event", "StreamEvent")], returns: .void,
                "Runs the handler on each event the stream receives, in order.", phases: .stream, protocols: [.eventStream]),
        .method("onMessage", [handler("message", "SocketMessage")], returns: .void,
                "Runs the handler on each message received, in order.", phases: .stream, protocols: [.webSocket]),
        .method("onMessage", [handler("message", "GRPCMessage")], returns: .void,
                "Runs the handler on each message received, in order.", phases: .stream, protocols: [.grpc]),
        .method("send", [ScriptParameter("message", .any, "Text, an `ArrayBuffer` or typed array for a binary message, or any other value as JSON.")],
                returns: .void, "Sends a message on the open connection, as given: `{{variables}}` in it aren't resolved.",
                phases: .stream, protocols: [.webSocket]),
        .method("send", [ScriptParameter("message", .any, "The message as an object, or its JSON text.")],
                returns: .void, "Sends a message on the call's open request stream, as given: `{{variables}}` in it aren't resolved.",
                phases: .stream, protocols: [.grpc]),
        .method("sendRequest", [ScriptParameter("request", .oneOf([.string, .named("OutgoingRequest")]),
                                                "A URL to GET, or the request to send: `{ method, url, headers, body, timeout }`.")],
                returns: .promise(.named("IncomingResponse")),
                "Sends a request from Reqling, as given: `{{variables}}` in it aren't resolved. Resolves with the response, "
                    + "whatever its status, and rejects when none comes back."),
        .method("runRequest", [ScriptParameter("request", .string, "The saved request's name or ID."),
                               ScriptParameter("options", .named("RunRequestOptions"),
                                               "`{ variables }`: values that beat every other for this request.", isOptional: true)],
                returns: .promise(.named("IncomingResponse")),
                "Sends a saved HTTP request as a run resolves it, auth included, without running its scripts or keeping it "
                    + "in its history."),
        .method("test", testParameters, returns: .void,
                "Runs a named test; it fails when the callback throws, its promise rejects, or it calls `done` with an error. One that "
                    + "takes `done` must call it before the script's top level, or the handler call the test is in, ends.",
                functionType: "TestFunction"),
        .method("expect", expectParameters, returns: .named("Expectation"), "Starts a Chai-style assertion about a value."),
        .property("crypto", .named("Crypto"), "Hashes and HMACs for signing requests.")
    ]

    /// A stream handler, which gets each `noun` the stream receives as a `type`.
    private static func handler(_ noun: String, _ type: String) -> ScriptParameter {
        ScriptParameter(
            "handler",
            .callback([ScriptParameter(noun, .named(type), "The \(noun) that arrived.")]),
            "Runs with each \(noun), and is awaited before the next."
        )
    }

    private static let infoMembers: [ScriptMember] = [
        .property("phase", .string, "`preRequest`, `stream`, or `postResponse`."),
        .property("level", .string, "Whose script this is: `project`, `folder`, or `request`."),
        .property("levelName", .string, "The project's, folder's, or request's name."),
        .property("requestName", .string, "The name of the request running."),
        .property("requestId", .string, "The ID of the request running."),
        .property("protocol", .string, "`http`, `grpc`, or `websocket`."),
        .property("environment", .string, "The active environment's name."),
        .property("iteration", .number, "Which iteration of a folder or project run this is, from 0; 0 when the request runs on its own."),
        .property("iterationCount", .number, "How many iterations the folder or project run makes; 1 when the request runs on its own.")
    ]

    private static func variableType(_ name: String, _ summary: String, source: ScriptVariableSource, named: Bool) -> ScriptType {
        let key = ScriptParameter("name", .string, "The variable's name.", completion: .variableName(source))
        let value = ScriptParameter("value", .any, "Its new value; anything but a string is stored as JSON.")
        let options = ScriptParameter("options", .named("VariableOptions"), "`{ secret: true }` keeps the value in the Keychain and masked.",
                                      isOptional: true)
        var members: [ScriptMember] = [
            .method("get", [key], returns: .optional(.string), "The variable's value, or `undefined`."),
            .method("set", [key, value, options], returns: .void,
                    "Sets a value; anything but a string is stored as JSON. `{ secret: true }` keeps it in the Keychain and masked."),
            .method("unset", [key], returns: .void, source == .all
                ? "Drops a value set earlier in this run."
                : "Hides the variable until its current value is reset in the Environments sheet."),
            .method("has", [key], returns: .boolean, "Whether the variable has a value."),
            .method("isSecret", [key], returns: .boolean, "Whether the variable's value is secret."),
            .method("toObject", returns: .object, "Every variable with its value.")
        ]
        if named {
            members.append(.property("name", .string, "The environment's name."))
        } else {
            members.append(.method("replaceIn", [ScriptParameter("text", .string, "Text holding `{{name}}` references.")], returns: .string,
                                   "Resolves `{{name}}` references as the request will."))
        }
        return ScriptType(name, summary, members: members)
    }

    private static let requestMembers: [ScriptMember] = [
        .property("protocol", .string, "`http`, `grpc`, or `websocket`."),
        .property("url", .string, "The URL without its query, its `:name` path variables as written, or a gRPC call's target."),
        .property("method", .string, "The HTTP method.", protocols: .http),
        .property("body", .optional(.named("RequestBody")), "The body as typed.", protocols: .http),
        .property("headers", .named("Rows"), "The headers, or a gRPC call's metadata."),
        .property("query", .named("Rows"), "The query parameters.", protocols: .withQuery),
        .property("pathVariables", .named("Rows"), "The path variables: one per `:name` in the URL, with its value.",
                  protocols: .withQuery),
        .property("metadata", .named("Rows"), "The call's metadata.", protocols: [.grpc]),
        .property("service", .string, "The call's service.", protocols: [.grpc]),
        .property("rpc", .string, "The call's method.", protocols: [.grpc]),
        .property("messages", .array(.string), "The messages it sends, as typed.", protocols: [.grpc, .webSocket])
    ]

    private static func rowsType(_ name: String, _ summary: String, mutable: Bool) -> ScriptType {
        let key = ScriptParameter("name", .string, "The entry's name; header names ignore case.")
        var members: [ScriptMember] = [
            .method("get", [key], returns: .optional(.string), "The first value with the name, or `undefined`; header names ignore case."),
            .method("has", [key], returns: .boolean, "Whether an entry has the name."),
            .method("all", returns: .array(.named("Row")), "Every entry, in order."),
            .method("toObject", returns: .object, "Every entry by name.")
        ]
        if mutable {
            let value = ScriptParameter("value", .any, "Its value; anything but a string is written as JSON.")
            members += [
                .method("upsert", [key, value], returns: .void, "Sets the first entry with the name, dropping the others, or adds one.",
                        phases: .pre),
                .method("add", [key, value], returns: .void, "Adds an entry.", phases: .pre),
                .method("remove", [key], returns: .void, "Drops every entry with the name.", phases: .pre)
            ]
        }
        return ScriptType(name, summary, members: members)
    }

    private static let cryptoMembers: [ScriptMember] = {
        let data = ScriptParameter("data", .string, "What to hash: UTF-8 text unless `inputEncoding` says hex or base64.")
        let options = ScriptParameter(
            "options",
            .object,
            "`{ encoding: \"hex\" | \"base64\", inputEncoding: \"utf8\" | \"hex\" | \"base64\" }`; hex output and UTF-8 input by default.",
            isOptional: true
        )
        let hmacOptions = ScriptParameter(
            "options",
            .object,
            "`{ encoding, inputEncoding, keyEncoding }`: hex output, and UTF-8 data and key, by default.",
            isOptional: true
        )
        let digests: [ScriptMember] = ["md5", "sha1", "sha256", "sha384", "sha512"].map { name in
            .method(name, [data, options], returns: .string, "The \(name.uppercased()) hash.")
        }
        return digests + [
            .method("hmac", [ScriptParameter("algorithm", .string, "`md5`, `sha1`, `sha256`, `sha384`, or `sha512`."),
                             ScriptParameter("key", .string, "The secret key: UTF-8 text unless `keyEncoding` says hex or base64."),
                             data, hmacOptions], returns: .string,
                    "An HMAC with `md5`, `sha1`, `sha256`, `sha384`, or `sha512`; `{ keyEncoding }` reads the key as hex or base64."),
            .method("randomUUID", returns: .string, "A random UUID.")
        ]
    }()

    private static let expectationMembers: [ScriptMember] = {
        let chain = ["to", "be", "been", "is", "that", "which", "and", "has", "have", "with", "at", "of", "same", "not", "deep", "own"]
        let chainMembers: [ScriptMember] = chain.map { .property($0, .named("Expectation"), "Reads on; `not` negates and `deep` compares deeply.") }
            + [.property("nested", .named("Expectation"), "Reads on, taking the names that follow as paths, such as `a.b[0]`.")]
        let value = ScriptParameter("expected", .any, "The value to compare with.")
        let bound = ScriptParameter("bound", .any, "A number, or a date to compare a date with.")
        let type = ScriptParameter(
            "type",
            .string,
            "`string`, `number`, `boolean`, `object`, `array`, `null`, `undefined`, `function`, `date`, `regexp`, `error`, `map`, or `set`."
        )
        let low = ScriptParameter("low", .any, "The lowest number or date allowed.")
        let high = ScriptParameter("high", .any, "The highest number or date allowed.")
        let pattern = ScriptParameter("pattern", .any, "A regular expression, such as `/^ok$/`.")
        let length = ScriptParameter("length", .number, "The length or size it must have.")
        let names = ScriptParameter("names", .string, "Every key it must have, or one array of them.", isRest: true)
        let thrown = ScriptParameter("expected", .any, "Text the error's message includes, a regular expression, an error type, or the error.",
                                     isOptional: true)
        let message = ScriptParameter("message", .any, "After an error or its type, text its message includes or a regular expression.",
                                      isOptional: true)
        let methods: [ScriptMember] = [
            .method("equal", [value], returns: .named("Expectation"), "Strictly equal, or deeply after `.deep`."),
            .method("eql", [value], returns: .named("Expectation"), "Deeply equal."),
            .method("include", [value], returns: .named("Expectation"), "Contains the value, substring, or subset."),
            .method("property", [ScriptParameter("name", .string, "The property's name."),
                                 ScriptParameter("value", .any, "The value it must have.", isOptional: true)],
                    returns: .named("Expectation"), "Has the property, with the value when given; chains on to it."),
            .method("a", [type], returns: .named("Expectation"), "Is of the type: `string`, `array`, `null`, …"),
            .method("an", [type], returns: .named("Expectation"), "As `a`."),
            .method("above", [bound], returns: .named("Expectation"), "Greater than."),
            .method("below", [bound], returns: .named("Expectation"), "Less than."),
            .method("least", [bound], returns: .named("Expectation"), "At least."),
            .method("most", [bound], returns: .named("Expectation"), "At most."),
            .method("within", [low, high], returns: .named("Expectation"), "In the range."),
            .method("match", [pattern], returns: .named("Expectation"), "Matches the regular expression."),
            .method("lengthOf", [length], returns: .named("Expectation"), "Has the length or size."),
            .method("oneOf", [ScriptParameter("values", .array(.any), "The values it may be.")], returns: .named("Expectation"),
                    "Is one of the values."),
            .method("keys", [names], returns: .named("Expectation"), "Has exactly the keys."),
            .method("members", [ScriptParameter("values", .array(.any), "The members it must have, in any order.")], returns: .named("Expectation"),
                    "Has the same members."),
            .method("throw", [thrown, message], returns: .named("Expectation"), "The function throws; chains on to the error.")
        ]
        let assertions = ["ok", "true", "false", "null", "undefined", "exist", "empty", "NaN"].map { name in
            ScriptMember.property(name, .named("Expectation"), "Asserts as it's read.")
        }
        return chainMembers + methods + assertions
    }()
}
