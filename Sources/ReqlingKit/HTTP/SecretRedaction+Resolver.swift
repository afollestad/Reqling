import ReqlingScriptProtocol

extension SecretRedaction {
    /// Masks the secrets in `resolver`'s scope, as stored and as resolved.
    init(resolver: TemplateResolver, coveringBase64: Bool = false) {
        self.init(secrets: Self.secrets(of: resolver), coveringBase64: coveringBase64)
    }

    static func secrets(of resolver: TemplateResolver) -> [String] {
        resolver.scope.entries.values.filter(\.isSecret).flatMap { [$0.value, resolver.resolve($0.value).value] }
    }
}
