import Foundation
import Observation
import ReqlingKit

/// Edits a project's environments, and the Global environment every project shares, as a draft that commits on Done,
/// so a half-typed secret is not written to the Keychain on every keystroke. Global comes first, then Default; neither
/// can be renamed or removed, and Global is never made active.
///
/// Done merges the draft into what is stored now (see `save()`), so an agent's or a `git pull`'s change made while the
/// sheet was open survives unless the sheet changed the same environment name, or the same field of a variable.
@MainActor
@Observable
final class EnvironmentEditorModel {
    let projectID: ProjectID
    var globalEnvironment: RequestEnvironment
    var defaultEnvironment: RequestEnvironment
    var environments: [RequestEnvironment]
    var selectedID: EnvironmentID
    /// Current values Reset, or Save as Value, is to drop on Done, by environment (`EnvironmentEditorModel+CurrentValues`).
    var stagedCurrentValueResets: [EnvironmentID: Set<String>] = [:]
    /// Environments whose every current value Reset All is to drop on Done, including any a script sets meanwhile.
    var stagedCurrentValueResetAll: Set<EnvironmentID> = []
    /// What the last Postman import put in the draft, for the footer until Done saves it
    /// (`EnvironmentEditorModel+PostmanImport.swift`).
    var postmanImportNote: String?

    @ObservationIgnored unowned let app: AppModel
    /// The environments as loaded or last saved: the base of Done's merge.
    @ObservationIgnored private(set) var baseGlobalEnvironment: RequestEnvironment
    @ObservationIgnored private(set) var baseDefaultEnvironment: RequestEnvironment
    @ObservationIgnored private(set) var baseEnvironments: [RequestEnvironment]
    /// See `EnvironmentEditorModel+UnreadSecrets.swift`.
    @ObservationIgnored let unreadSecrets: Set<VariableID>

    init(projectID: ProjectID, app: AppModel) {
        self.projectID = projectID
        self.app = app
        let document = app.library.document(projectID)
        globalEnvironment = app.library.globalEnvironment
        baseGlobalEnvironment = app.library.globalEnvironment
        let defaultEnvironment = document?.defaultEnvironment ?? RequestEnvironment(name: RequestEnvironment.defaultName)
        let environments = document?.environments ?? []
        self.defaultEnvironment = defaultEnvironment
        self.environments = environments
        baseDefaultEnvironment = defaultEnvironment
        baseEnvironments = environments
        unreadSecrets = Self.unreadSecrets(in: app.library, project: projectID)
        selectedID = app.activeEnvironmentID(for: projectID) ?? defaultEnvironment.id
    }

    /// The heading over the project's own environments, so they never read as shared like Global.
    var projectName: String {
        app.library.document(projectID)?.name ?? ""
    }

    /// Default first, then the others: the project's own, which the list shows under its name.
    var projectEnvironments: [RequestEnvironment] {
        [defaultEnvironment] + environments
    }

    var allEnvironments: [RequestEnvironment] {
        [globalEnvironment] + projectEnvironments
    }

    var isGlobalSelected: Bool {
        selectedID == globalEnvironment.id
    }

    var isDefaultSelected: Bool {
        selectedID == defaultEnvironment.id
    }

    /// Whether the selection can be removed: only a project's own environments other than Default can.
    var canRemoveSelected: Bool {
        canRemove(selectedID)
    }

    func canRemove(_ id: EnvironmentID) -> Bool {
        !editsOnlySecretValues && environments.contains { $0.id == id }
    }

    /// Whether the project is shared with this person to view: its environments stay as its owner has them, but for this
    /// person's own secret values, which never reach anyone else (`ProjectLibrary.setSecretValues`). Global stays theirs.
    var editsOnlySecretValues: Bool {
        app.library.project(projectID)?.readOnlyReason == .sharedReadOnly
    }

    /// Whether the selected environment takes only secret values: one of a project shared to view.
    var isSelectedLocked: Bool {
        editsOnlySecretValues && !isGlobalSelected
    }

    static let reservedNameWarning = "“\(RequestEnvironment.globalName)” is reserved for the environment every project shares."

    /// Why Done is refused, if it is: one of the project's environments is named like Global, a name reserved for it.
    var reservedNameProblem: String? {
        guard environments.contains(where: { RequestEnvironment.isGlobalName($0.name) }) else {
            return nil
        }
        return "\(Self.reservedNameWarning) Rename the environment using it."
    }

    var selected: RequestEnvironment {
        get {
            allEnvironments.first { $0.id == selectedID } ?? defaultEnvironment
        }
        set {
            if newValue.id == globalEnvironment.id {
                globalEnvironment = RequestEnvironment.global(variables: newValue.variables)
            } else if newValue.id == defaultEnvironment.id {
                defaultEnvironment = newValue
                defaultEnvironment.name = RequestEnvironment.defaultName
            } else if let index = environments.firstIndex(where: { $0.id == newValue.id }) {
                environments[index] = newValue
            }
        }
    }

    /// Keys used more than once in the selected environment; the last enabled one wins when resolving.
    var duplicateKeys: [String] {
        let keys = selected.variables.filter(\.isEnabled).map(\.key).filter { !$0.isEmpty }
        return Dictionary(grouping: keys, by: { $0 }).filter { $0.value.count > 1 }.keys.sorted()
    }

    func addEnvironment() {
        guard !editsOnlySecretValues else {
            return
        }
        let environment = RequestEnvironment(name: uniqueName("New Environment"))
        environments.append(environment)
        selectedID = environment.id
    }

    func removeEnvironment(_ id: EnvironmentID) {
        guard canRemove(id) else {
            return
        }
        environments.removeAll { $0.id == id }
        if selectedID == id {
            selectedID = defaultEnvironment.id
        }
    }

    func duplicateEnvironment(_ id: EnvironmentID) {
        guard !editsOnlySecretValues, let source = allEnvironments.first(where: { $0.id == id }), !hasUnreadSecrets(source) else {
            return
        }
        let copy = RequestEnvironment(
            name: uniqueName("\(source.name) Copy"),
            variables: source.variables.map { Variable(key: $0.key, value: $0.value, isEnabled: $0.isEnabled, isSecret: $0.isSecret) }
        )
        environments.append(copy)
        selectedID = copy.id
    }

    /// Merges the draft into the stored environments, three-way against what the sheet loaded: environments per ID
    /// (Global and Default included), each one's name as a field and its variables per ID (`ListMerge`). Whatever the
    /// sheet left alone takes the stored version, deletions included. Secret values travel with their variables,
    /// and the library's mutations store and delete them by comparing what the merge produced with what was stored, so a
    /// blank for one nobody could read mustn't reach it (`keepingUnread`).
    ///
    /// Global saves first, in its own write: when the project's save then fails, Global's base already matches what
    /// was stored, so Done again merges only what is still unsaved.
    @discardableResult
    func save() -> Bool {
        guard reservedNameProblem == nil, saveGlobalEnvironment(), let (mergedDefault, mergedEnvironments) = saveProjectEnvironments() else {
            return false
        }
        let activeID = app.workspace.projectState(projectID).activeEnvironmentID
        let isActiveDeleted = baseEnvironments.contains { $0.id == activeID }
            && !(environments + mergedEnvironments).contains { $0.id == activeID }
        let isSelectedNew = !baseEnvironments.contains { $0.id == selectedID } && mergedEnvironments.contains { $0.id == selectedID }
        defaultEnvironment = mergedDefault
        environments = mergedEnvironments
        baseDefaultEnvironment = mergedDefault
        baseEnvironments = mergedEnvironments
        // Only one added here: activating one merely viewed or edited could point the next Send at the wrong server.
        if isSelectedNew {
            app.setActiveEnvironment(selectedID, for: projectID)
        } else if isActiveDeleted {
            // Its ID, left there, would make it active again if git or the Trash brought it back.
            app.setActiveEnvironment(mergedDefault.id, for: projectID)
        }
        applyStagedCurrentValueResets()
        return true
    }

    /// The project's environments after Done: merged and saved, or as stored when the sheet changed none of them, since
    /// a read-only project refuses even an empty save and Done may have changed only Global.
    private func saveProjectEnvironments() -> (RequestEnvironment, [RequestEnvironment])? {
        if editsOnlySecretValues {
            return saveSecretValuesOnly()
        }
        let draftDefault = defaultEnvironment
        let draftEnvironments = environments.map { environment in
            var trimmed = environment
            trimmed.name = environment.name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled" : environment.name
            return trimmed
        }
        let baseDefault = baseDefaultEnvironment
        let base = baseEnvironments
        if draftDefault == baseDefault, draftEnvironments == base, let document = app.library.document(projectID) {
            return (document.defaultEnvironment, document.environments)
        }
        let unread = unreadSecrets
        return app.perform("Couldn't Save the Environments") {
            try app.library.mutate(projectID) { document in
                let keptDefault = Self.keepingUnread(unread, base: baseDefault, draft: draftDefault, stored: document.defaultEnvironment)
                document.defaultEnvironment = Self.merge(base: baseDefault, draft: keptDefault, stored: document.defaultEnvironment)
                document.environments = ListMerge.merge(
                    base: base,
                    draft: draftEnvironments.map { draft in
                        Self.keepingUnread(unread, base: base.first { $0.id == draft.id }, draft: draft, stored: document.environment(draft.id))
                    },
                    stored: document.environments,
                    mergeEdited: Self.merge(base:draft:stored:)
                )
                return (document.defaultEnvironment, document.environments)
            }
        }
    }

    /// A project shared to view keeps its environments as they're stored; only the secret values changed here go, as
    /// this person's own.
    private func saveSecretValuesOnly() -> (RequestEnvironment, [RequestEnvironment])? {
        let base = Dictionary(([baseDefaultEnvironment] + baseEnvironments).map { ($0.id, $0) }) { first, _ in first }
        var values: [String: String] = [:]
        for environment in projectEnvironments {
            let before = Dictionary((base[environment.id]?.variables ?? []).map { ($0.id, $0.value) }) { first, _ in first }
            for variable in environment.variables where variable.isSecret && before[variable.id] != variable.value {
                values[SecretKey.variable(variable.id, in: environment.id)] = variable.value
            }
        }
        return app.perform("Couldn't Save Your Secret Values") {
            try app.library.setSecretValues(values, in: projectID)
            guard let document = app.library.document(projectID) else {
                throw ProjectStorageError.projectNotFound
            }
            return (document.defaultEnvironment, document.environments)
        }
    }

    private func saveGlobalEnvironment() -> Bool {
        let draft = globalEnvironment
        let base = baseGlobalEnvironment
        let unread = unreadSecrets
        let merged = app.perform("Couldn't Save the Environments") {
            try app.library.mutateGlobalEnvironment { stored in
                stored = Self.merge(base: base, draft: Self.keepingUnread(unread, base: base, draft: draft, stored: stored), stored: stored)
            }
            return app.library.globalEnvironment
        }
        guard let merged else {
            return false
        }
        globalEnvironment = merged
        baseGlobalEnvironment = merged
        return true
    }

    /// One environment both sides may have changed: the name as one field, the variables per ID.
    private nonisolated static func merge(base: RequestEnvironment, draft: RequestEnvironment, stored: RequestEnvironment) -> RequestEnvironment {
        var merged = stored
        if draft.name != base.name {
            merged.name = draft.name
        }
        merged.variables = ListMerge.merge(base: base.variables, draft: draft.variables, stored: stored.variables, mergeEdited: mergeVariable)
        return merged
    }

    /// A variable both sides changed, with the sheet's version of only what it changed: a secret the Keychain refused when
    /// the sheet opened is blank there. Kept secret when either side has it secret, unless the sheet turned that off for the
    /// value it shows: otherwise a value typed in one place as a secret could land in a file because the other place changed
    /// the flag meanwhile.
    private nonisolated static func mergeVariable(base: Variable, draft: Variable, stored: Variable) -> Variable {
        var merged = stored
        if draft.key != base.key {
            merged.key = draft.key
        }
        if draft.value != base.value {
            merged.value = draft.value
        }
        if draft.isEnabled != base.isEnabled {
            merged.isEnabled = draft.isEnabled
        }
        let isTurnedOffForItsValue = base.isSecret && !draft.isSecret && merged.value == draft.value
        merged.isSecret = !isTurnedOffForItsValue && (draft.isSecret || stored.isSecret)
        return merged
    }

    private func uniqueName(_ base: String) -> String {
        let names = Set(allEnvironments.map(\.name))
        guard names.contains(base) else {
            return base
        }
        var suffix = 2
        while names.contains("\(base) \(suffix)") {
            suffix += 1
        }
        return "\(base) \(suffix)"
    }
}
