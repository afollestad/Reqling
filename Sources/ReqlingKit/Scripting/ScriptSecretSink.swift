/// Gathers every value a run's scripts made secret, for output built outside the run. MCP masks with the project's
/// secrets as they stood before the run, which miss a value a script made secret, such as a run-local signature that
/// is never stored anywhere.
@MainActor
final class ScriptSecretSink {
    private(set) var values: Set<String> = []

    func collect(_ secrets: Set<String>) {
        values.formUnion(secrets)
    }

    /// `mask` with the collected secrets masked too.
    func masking(_ mask: SecretMask) -> SecretMask {
        mask.adding(values)
    }
}
