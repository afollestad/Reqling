import Foundation
import ReqlingScriptProtocol

/// GraphQL schemas for requests, resolved the way their runs are: the request's URL, query parameters, headers, auth
/// (its folders' and project's too), environment, and certificates. Introspection is sent outside run tracking, so it
/// never shows as a run, records history, or counts as in flight; it uses the project's executor, so it shares the
/// project's cookies and connections.
extension RequestRunner {
    /// The schema a GraphQL request's editor, browser, and tools use: from its schema file, or else from the cache or
    /// the server (`GraphQLSchemaService`). `refresh` asks the server even when a schema is cached.
    public func graphQLSchema(
        for request: RequestNodeID,
        in project: ProjectID,
        refresh: Bool = false,
        options: RunOptions = RunOptions()
    ) async throws(RunFailure) -> GraphQLSchemaSnapshot {
        let found = try graphQLContext(request, in: project, options: options)
        guard case .introspection = found.spec.body.graphQL.schema else {
            return try await graphQLSchemaFile(found)
        }
        let (probe, probeTLS) = try graphQLEndpoint(found, project: project, options: Self.probeOptions(options))
        if !refresh, let cached = await found.service.cached(probe, in: project) {
            return cached
        }
        // Asking the server: the pre-request scripts run first, in preview, so a header they compute reaches it. The
        // probe's key stays the cache key, or a query parameter a script changes on each run would refetch every time.
        let session = try await previewScripts(request, in: project, options: options)
        do throws(RunFailure) {
            let scripted = try session.map { session throws(RunFailure) in
                try graphQLContext(request, in: project, options: options, session: session)
            } ?? found
            var endpoint = try graphQLEndpoint(scripted, project: project, options: options, key: probe.key, reusing: probeTLS).endpoint
            // An agent can read the URL from the cache later, when nothing knows what secrets the scripts put in it.
            endpoint.shownURL = SecretRedaction(secrets: scripted.context.redaction.plainValues, coveringBase64: true)
                .apply(endpoint.shownURL)
            do throws(GraphQLSchemaLookupError) {
                return try await found.service.introspected(endpoint, in: project, refresh: refresh)
            } catch {
                throw Self.lookupFailure(error).redacting(scripted.context.redaction)
            }
        } catch {
            throw error.noting(session)
        }
    }

    public func hasSentRequests(in project: ProjectID) -> Bool {
        workspace.projectState(project).hasSentRequests
    }

    /// Called as a run's transport starts: one refused before that sent nothing, and doesn't count.
    func noteSending(from project: ProjectID) {
        workspace.updateProject(project) { $0.hasSentRequests = true }
    }

    /// Takes a project with runs from before sends were noted as sent from. Only once, since a request moved into a
    /// project brings its runs along.
    func countEarlierRuns() {
        guard !workspace.state.notesSends else {
            return
        }
        for project in library.projects where history.hasRuns(in: project.id) {
            noteSending(from: project.id)
        }
        workspace.update { $0.notesSends = true }
    }

    /// Whether introspecting for `request` should wait until the person reloads or something is sent from `project`.
    /// Opening a request introspects by itself, and whoever made an imported or cloned project chose the server and
    /// what it's sent, so until then nothing goes out that resolves a value of this person's own, or that scripts add.
    public func introspectionWaits(for request: RequestNodeID, in project: ProjectID) -> Bool {
        guard !hasSentRequests(in: project),
              let found = try? graphQLContext(request, in: project, options: RunOptions()),
              case .introspection = found.spec.body.graphQL.schema else {
            return false
        }
        let spec = Self.introspectionSpec(found.spec, query: GraphQLIntrospection.probeQuery)
        return sendsPersonalValues(found.context) { context throws(RunFailure) in
            try preparedHTTP(spec, context: context, options: Self.probeOptions(RunOptions())).unresolvedVariables
        }
    }

    /// Whether a schema lookup for `context`'s request would send a value the project's files don't hold (a secret, a
    /// Global variable, or a current value a script set), in an auth it inherits or another variable's value included,
    /// or run trusted pre-request scripts, which can add any. `resolving` resolves what the lookup sends with a context,
    /// and returns the names it couldn't.
    func sendsPersonalValues(_ context: RunContext, resolving: (RunContext) throws(RunFailure) -> [String]) -> Bool {
        if runsPreRequestScripts(context) {
            return true
        }
        let entries = context.resolver.scope.entries
        let global = library.globalEnvironment.id
        let personal = entries.filter { _, entry in
            if case .environment(global, _) = entry.source {
                return true
            }
            return entry.isSecret || entry.isCurrentValue
        }
        guard !personal.isEmpty else {
            return false
        }
        var without = context
        without.resolver = TemplateResolver(scope: VariableScope(entries: entries.filter { personal[$0.key] == nil }), dynamic: dynamic)
        do {
            return try resolving(without).contains { personal[$0] != nil }
        } catch {
            // Such as a URL that is one only once a Global variable gives its host.
            return (try? resolving(context)) != nil
        }
    }

    func runsPreRequestScripts(_ context: RunContext) -> Bool {
        workspace.projectState(context.document.id).scriptTrust == .trusted
            && !context.document.scriptLevels(of: context.item, phase: .preRequest).isEmpty
    }

    /// For a lookup that only reads the cache key, so a name only the pre-request scripts define doesn't fail before
    /// they run.
    static func probeOptions(_ options: RunOptions) -> RunOptions {
        var options = options
        options.allowUnresolved = true
        return options
    }

    private func graphQLSchemaFile(_ found: GraphQLContext) async throws(RunFailure) -> GraphQLSchemaSnapshot {
        guard case .file(let reference) = found.spec.body.graphQL.schema else {
            throw RunFailure(kind: .invalidRequest, message: "The request has no schema file.")
        }
        do throws(GraphQLSchemaLookupError) {
            return try await found.service.file(reference, in: .graphQLSchema(found.context.item.id), paths: found.context.paths)
        } catch {
            throw Self.lookupFailure(error).redacting(found.context.redaction)
        }
    }

    /// The schema a GraphQL request would use if it is already at hand (its file, or a cached introspection), without
    /// asking the server.
    public func cachedGraphQLSchema(
        for request: RequestNodeID,
        in project: ProjectID,
        options: RunOptions = RunOptions()
    ) async -> GraphQLSchemaSnapshot? {
        guard let found = try? graphQLContext(request, in: project, options: options) else {
            return nil
        }
        switch found.spec.body.graphQL.schema {
        case .file(let reference):
            return try? await found.service.file(reference, in: .graphQLSchema(found.context.item.id), paths: found.context.paths)
        case .introspection:
            guard let endpoint = try? graphQLEndpoint(found, project: project, options: Self.probeOptions(options)).endpoint else {
                return nil
            }
            return await found.service.cached(endpoint, in: project)
        }
    }

    private func graphQLContext(
        _ request: RequestNodeID,
        in project: ProjectID,
        options: RunOptions,
        session: ScriptSession? = nil
    ) throws(RunFailure) -> GraphQLContext {
        guard let service = graphQLSchemas else {
            throw RunFailure(kind: .invalidRequest, message: "GraphQL schemas are not available here.")
        }
        let context = try runContext(request, in: project, options: options, session: session)
        guard let spec = context.item.kind.httpSpec, spec.body.mode == .graphQL else {
            throw RunFailure(kind: .invalidRequest, message: "“\(context.item.name)” does not send a GraphQL body.")
        }
        // The body policy is the one gate on bodies: a GET in GraphQL mode sends none, so it has no schema to check.
        guard spec.method.bodyPolicy.allowsBody else {
            throw RunFailure(kind: .invalidRequest, message: "\(spec.method.rawValue) requests do not send a GraphQL body; use POST.")
        }
        return GraphQLContext(service: service, context: context, spec: spec, scriptChanges: session?.changes)
    }

    private struct GraphQLContext {
        let service: GraphQLSchemaService
        let context: RunContext
        let spec: HTTPRequestSpec
        /// The pre-request scripts' header and query changes, already in `spec`, for masking; `nil` when none ran.
        let scriptChanges: [ScriptRequestChange]?
    }

    /// The request as introspection sends it: a POST of the query as a GraphQL body, its own query parameters,
    /// headers, and auth kept, and `Content-Type` set even if the request turned the automatic one off. `key`, when
    /// given, replaces the one this request would be cached under, and `earlier` is TLS built for the same lookup.
    private func graphQLEndpoint(
        _ found: GraphQLContext,
        project: ProjectID,
        options: RunOptions,
        key: String? = nil,
        reusing earlier: PreparedTLS? = nil
    ) throws(RunFailure) -> (endpoint: GraphQLEndpoint, tls: PreparedTLS) {
        let (spec, context) = (found.spec, found.context)
        // Takes the runner rather than capturing it, so `send` holds it weakly.
        let prepare = { (runner: RequestRunner, query: String) throws(RunFailure) -> PreparedHTTPRequest in
            var prepared = try runner.preparedHTTP(Self.introspectionSpec(spec, query: query), context: context, options: options)
            if let changes = found.scriptChanges {
                prepared.markScriptChanges(changes, redaction: context.redaction)
            }
            return prepared
        }
        let probe = try prepare(self, GraphQLIntrospection.probeQuery)
        let prepared = try tls(for: probe, project: project, context: context, reusing: earlier)
        let tls = prepared.context
        let isHTTPS = probe.urlRequest.url?.scheme?.lowercased() == "https"
        // The masked URL, so rotating a secret token does not refetch, with fixed built-in values, so `{{$uuid}}` in it
        // doesn't make every lookup a new endpoint's, and the certificates only where they apply.
        var fixed = context
        fixed.resolver = TemplateResolver(scope: context.resolver.scope, dynamic: .fixed)
        let keySpec = Self.introspectionSpec(spec, query: GraphQLIntrospection.probeQuery)
        let keyURL = try preparedHTTP(keySpec, context: fixed, options: options).summary.url
        let probeKey = [keyURL, probe.verifyTLS ? "verified" : "unverified", isHTTPS ? tls.fingerprint.base64EncodedString() : ""]
            .joined(separator: "\n")
        let executor = executor(for: project)
        let fetcher = found.service.fetcher
        let redaction = context.redaction
        let endpoint = GraphQLEndpoint(
            key: key ?? probeKey,
            shownURL: probe.summary.url,
            send: { [weak self] query throws(RunFailure) in
                guard let self else {
                    throw RunFailure(kind: .cancelled, message: HTTPExecutionError.cancelled.localizedDescription)
                }
                let prepared = query == GraphQLIntrospection.probeQuery ? probe : try prepare(self, query)
                do {
                    return try await fetcher.send(prepared, tls: tls, on: executor)
                } catch {
                    throw Self.failure(for: error).redacting(prepared.redaction)
                }
            },
            mask: { redaction.apply($0) }
        )
        return (endpoint, prepared)
    }

    static func introspectionSpec(_ spec: HTTPRequestSpec, query: String) -> HTTPRequestSpec {
        var spec = spec
        spec.method = .post
        spec.body = HTTPBody(mode: .graphQL, graphQL: GraphQLBody(query: query, operationName: GraphQLIntrospection.operationName))
        spec.disabledAutoHeaders.removeAll { $0.caseInsensitiveCompare("Content-Type") == .orderedSame }
        return spec
    }

    private static func lookupFailure(_ error: GraphQLSchemaLookupError) -> RunFailure {
        switch error {
        case .request(let failure): failure
        case .unreadable(let message): RunFailure(kind: .invalidRequest, message: message)
        case .refused, .introspection: RunFailure(kind: .transport, message: error.localizedDescription)
        }
    }
}
