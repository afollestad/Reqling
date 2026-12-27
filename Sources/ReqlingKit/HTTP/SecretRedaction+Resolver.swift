import ReqlingScriptProtocol

extension SecretRedaction {
    /// Masks the secrets in `resolver`'s scope, as stored and as resolved.
    init(resolver: TemplateResolver, coveringBase64: Bool = false) {
        let secrets = resolver.scope.entries.values.filter(\.isSecret).flatMap { entry in
            [entry.value, resolver.resolve(entry.value).value]
        }
        self.init(secrets: secrets, coveringBase64: coveringBase64)
    }
}
