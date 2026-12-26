import Foundation
import ReqlingScriptProtocol

/// A request built as given, for one a script sends (`rq.sendRequest`): its text is never resolved, since scripts
/// treat `{{name}}` as plain text, and no auth or file goes into it. What every request gets still applies: the
/// method's `bodyPolicy`; Settings' defaults for redirects and TLS, and for the timeout unless the script gives one; the
/// automatic `Accept` and `User-Agent` unless the script names them; and a summary with `redaction`'s secrets masked, as
/// a script may have put one in.
extension HTTPRequestBuilder {
    static func prepareLiteral(
        _ request: ScriptFetchRequest,
        defaults: HTTPRequestDefaults,
        userAgent: String,
        redaction: SecretRedaction
    ) throws(HTTPBuildError) -> PreparedHTTPRequest {
        let name = request.method
        let body = request.body
        let method = HTTPMethod(rawValue: name)
        guard method.isValid else {
            throw .invalidMethod(name)
        }
        if body != nil, !method.bodyPolicy.allowsBody {
            throw .bodyNotAllowed(name)
        }
        let url: URL
        do {
            url = try buildURL(request.url, query: [])
        } catch {
            throw .invalidURL(redaction.apply(request.url))
        }
        var urlRequest = URLRequest(url: url)
        urlRequest.httpMethod = name
        urlRequest.timeoutInterval = request.timeoutSeconds ?? defaults.timeoutSeconds
        urlRequest.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        let headers = try headers(request.headers, userAgent: userAgent, redaction: redaction)
        // Without this, URLSession attaches cookies from its jar on top of any the script wrote.
        urlRequest.httpShouldHandleCookies = !headers.contains { $0.name.sent.lowercased() == "cookie" }
        for header in headers {
            urlRequest.addValue(header.value.sent, forHTTPHeaderField: header.name.sent)
        }
        urlRequest.httpBody = body
        return PreparedHTTPRequest(
            urlRequest: urlRequest,
            followRedirects: defaults.followRedirects,
            verifyTLS: defaults.verifyTLS,
            unresolvedVariables: [],
            // Masking changed it, so it carries a secret, whatever its name.
            credentialHeaderNames: Set(headers.filter { $0.value.sent != $0.value.shown }.map { $0.name.sent.lowercased() }),
            summary: ResolvedHTTPRequest(
                method: name,
                url: redaction.apply(url.absoluteString),
                headers: headers.map { KeyValuePair(key: $0.name.shown, value: $0.value.shown) },
                bodyPreview: body.flatMap { String(data: $0.prefix(ResolvedHTTPRequest.bodyPreviewLimit), encoding: .utf8) }.map(redaction.apply),
                bodyByteCount: body?.count ?? 0
            ),
            redaction: redaction
        )
    }

    /// The script's `rows`, then the automatic headers it doesn't name.
    private static func headers(_ rows: [ScriptRow], userAgent: String, redaction: SecretRedaction) throws(HTTPBuildError) -> [Header] {
        let headers = rows.map { row in
            Header(
                name: Resolved(sent: row.name, shown: redaction.apply(row.name)),
                value: Resolved(sent: row.value, shown: redaction.apply(row.value))
            )
        }
        for header in headers {
            try header.check()
        }
        let named = Set(headers.map { $0.name.sent.lowercased() })
        let automatic = [("Accept", "*/*"), ("User-Agent", userAgent)]
        return headers + automatic.filter { !named.contains($0.0.lowercased()) }.map { Header(name: Resolved($0.0), value: Resolved($0.1)) }
    }
}
