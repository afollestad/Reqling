import ReqlingKit

/// Secrets the Keychain refused when the sheet opened. Each shows blank though it may hold a value, so nothing done here
/// may take that blank for the value.
extension EnvironmentEditorModel {
    func isUnread(_ variable: Variable) -> Bool {
        variable.isSecret && variable.value.isEmpty && unreadSecrets.contains(variable.id)
    }

    func hasUnreadSecrets(_ environment: RequestEnvironment) -> Bool {
        environment.variables.contains(where: isUnread)
    }

    /// What is wrong with the selected environment's values, shown above them.
    var selectedIssue: String? {
        guard hasUnreadSecrets(selected) else {
            return isGlobalSelected ? app.library.globalEnvironmentIssue : nil
        }
        let refused = "Secret values could not be read from the Keychain, so they show blank."
        return isSelectedLocked ? refused : refused + " Until you open this sheet again, this environment can't be duplicated and they stay secret."
    }

    static func unreadSecrets(in library: ProjectLibrary, project: ProjectID) -> Set<VariableID> {
        var environments: [RequestEnvironment] = []
        if library.hasUnreadSecrets(in: .global) {
            environments.append(library.globalEnvironment)
        }
        if library.hasUnreadSecrets(in: .project(project)) {
            environments += library.document(project)?.allEnvironments ?? []
        }
        return Set(environments.flatMap(\.variables).filter { $0.isSecret && $0.value.isEmpty }.map(\.id))
    }

    /// `draft`, if edited, without the blanks in `unread` that would replace a value: one turned off as a secret stays
    /// secret, and one whose variable `stored` no longer has goes, as it would come back with no value.
    nonisolated static func keepingUnread(
        _ unread: Set<VariableID>,
        base: RequestEnvironment?,
        draft: RequestEnvironment,
        stored: RequestEnvironment?
    ) -> RequestEnvironment {
        guard draft != base else {
            return draft
        }
        let held = Set(stored?.variables.map(\.id) ?? [])
        var kept = draft
        kept.variables = draft.variables.compactMap { variable in
            guard variable.value.isEmpty, unread.contains(variable.id) else {
                return variable
            }
            var secret = variable
            secret.isSecret = true
            return held.contains(variable.id) ? secret : nil
        }
        return kept
    }
}
