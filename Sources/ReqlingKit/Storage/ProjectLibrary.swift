import Foundation
import Observation

/// The projects Reqling knows about, loaded into memory, and the single path for changing them, plus the Global
/// environment they all share (`ProjectLibrary+GlobalEnvironment.swift`).
///
/// Every edit, from the UI or the MCP server, goes through `mutate`, which saves the folder before publishing the
/// new document. Memory therefore always matches disk after a mutation, which is what lets an external-change reload
/// compare content instead of tracking which writes were Reqling's own.
@MainActor
@Observable
public final class ProjectLibrary {
    public private(set) var projects: [LibraryProject] = []
    /// The variables every project sees beneath its own Default. Set only by `mutateGlobalEnvironment` and its loader.
    public internal(set) var globalEnvironment = RequestEnvironment.global()
    /// Why Global loaded incomplete (its file set aside, or its secret values unreadable), if it did.
    public internal(set) var globalEnvironmentIssue: String?
    /// Whether Global's file, or the list of projects, couldn't be read at launch and was set aside, so it loaded empty.
    /// Sync then treats it as unknown rather than as everything deleted, or as every project removed.
    @ObservationIgnored var globalEnvironmentWasSetAside = false
    @ObservationIgnored var registryWasSetAside = false
    /// What scripts set on this Mac over the saved values. Edits of saved values through `mutate` and
    /// `mutateGlobalEnvironment` drop the matching ones (`ProjectLibrary+CurrentValues.swift`).
    @ObservationIgnored public let currentValues: CurrentValueStore
    /// Told about every change to a project, Global, or current values made on this Mac (`LibraryChange`), never about
    /// one a sync applied (`ProjectLibrary+Sync.swift`), so applying a change never sends it back. Set once, by sync.
    @ObservationIgnored public var changeObserver: ((LibraryChange) -> Void)?
    /// Told when a project in `awaitingRelaunch` loads, which has the work a launch does for the others still to do. Set
    /// once, by the app.
    @ObservationIgnored public var lateLoadObserver: ((ProjectID) -> Void)?
    /// Set while a sync entry point writes, so even a reload after its failed save reports nothing back.
    @ObservationIgnored var isApplyingSync = false

    @ObservationIgnored let configuration: Configuration
    /// Whether Global's secret values still sit blank because loading could not read them (`reloadGlobalSecretsIfUnread`).
    @ObservationIgnored var globalSecretsUnread = false
    /// The projects whose secret values still sit blank because loading could not read them; see
    /// `reloadSecretsIfUnread(for:)`.
    @ObservationIgnored var projectsWithUnreadSecrets: Set<ProjectID> = []
    @ObservationIgnored private var indexes: [ProjectID: ProjectDiskIndex] = [:]
    @ObservationIgnored private var monitors: [ProjectID: any ProjectChangeMonitor] = [:]
    @ObservationIgnored private(set) var awaitingRelaunch = ProjectsAwaitingRelaunch()

    public struct Configuration {
        /// The list of known project folders, in display order.
        public var registryURL: URL
        /// Where new projects go when no location is chosen.
        public var defaultProjectsDirectory: URL
        /// The Global environment's file, kept on this Mac rather than in any project.
        public var globalEnvironmentURL: URL
        /// The values scripts set on this Mac (`CurrentValueStore`).
        public var currentValuesURL: URL
        public var secretStore: any SecretStore
        public var trasher: any FileTrashing
        /// `nil` disables watching, as tests do.
        public var monitorFactory: ProjectChangeMonitorFactory?

        public init(
            registryURL: URL,
            defaultProjectsDirectory: URL,
            globalEnvironmentURL: URL,
            currentValuesURL: URL,
            secretStore: any SecretStore,
            trasher: any FileTrashing,
            monitorFactory: ProjectChangeMonitorFactory?
        ) {
            self.registryURL = registryURL
            self.defaultProjectsDirectory = defaultProjectsDirectory
            self.globalEnvironmentURL = globalEnvironmentURL
            self.currentValuesURL = currentValuesURL
            self.secretStore = secretStore
            self.trasher = trasher
            self.monitorFactory = monitorFactory
        }
    }

    public init(configuration: Configuration) {
        self.configuration = configuration
        currentValues = CurrentValueStore(url: configuration.currentValuesURL, secretStore: configuration.secretStore)
        loadRegistry()
        loadGlobalEnvironment()
        currentValues.onChange = { [weak self] in
            self?.notify(.currentValues)
        }
    }

    // MARK: - Queries

    public func project(_ id: ProjectID) -> LibraryProject? {
        projects.first { $0.id == id }
    }

    public func document(_ id: ProjectID) -> ProjectDocument? {
        project(id)?.document
    }

    // MARK: - Library membership

    /// Creates a project folder named after `name` inside `directory` (default: the library's projects folder).
    @discardableResult
    public func createProject(named name: String, in directory: URL? = nil) throws -> ProjectID {
        let parent = directory ?? configuration.defaultProjectsDirectory
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = availableFolderURL(for: name, in: parent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let document = ProjectDocument(name: name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "Untitled" : name)
        let index = try ProjectWriter(root: folder, trasher: configuration.trasher).save(document, previous: ProjectDiskIndex())
        indexes[document.id] = index
        projects.append(LibraryProject(id: document.id, url: folder, status: .loaded(document)))
        startMonitoring(document.id, at: folder)
        saveRegistry()
        notify(.project(document.id))
        return document.id
    }

    /// Adds an existing project folder, such as one checked into an API's repository.
    @discardableResult
    public func addProjectFolder(_ url: URL) throws -> ProjectID {
        let result = try ProjectReader(root: url).read()
        // A folder whose ID changed is still listed under its old one.
        guard !projects.contains(where: { $0.id == result.document.id || Self.isSameFolder($0.url, url) }) else {
            throw ProjectStorageError.alreadyInLibrary
        }
        register(result, at: url)
        notify(.project(result.document.id))
        return result.document.id
    }

    /// Forgets a project without touching its folder or secrets, so adding the folder back restores everything.
    public func removeProject(_ id: ProjectID) {
        unregister(id)
        notify(.removed(id))
    }

    /// Lists and watches a folder just read, as adding it does.
    private func register(_ result: ProjectReader.Result, at url: URL) {
        projects.append(makeLoadedProject(result, url: url))
        indexes[result.document.id] = result.index
        startMonitoring(result.document.id, at: url)
        saveRegistry()
    }

    /// `removeProject` without telling the observer, which a deletion tells as one instead.
    private func unregister(_ id: ProjectID) {
        monitors.removeValue(forKey: id)?.stop()
        indexes[id] = nil
        awaitingRelaunch.forget(id)
        projects.removeAll { $0.id == id }
        saveRegistry()
    }

    /// Moves the project folder to the Trash, removes it from the library, and deletes its secrets and current values.
    public func deleteProject(_ id: ProjectID) throws {
        let project = try deletableProject(id)
        monitors.removeValue(forKey: id)?.stop()
        try trashFolder(of: project)
        try? configuration.secretStore.setSecrets([:], for: id)
        currentValues.forget(id)
        unregister(id)
        notify(.deleted(id, wasShared: project.sharing != nil))
    }

    /// Moves a project another Mac deleted to the Trash and removes it, keeping its secrets and current values, so Put
    /// Back and Add Project Folder restore all of it. Tells the observer nothing; sync applied it.
    func deleteSyncedProject(_ id: ProjectID) throws {
        guard let project = project(id) else {
            throw ProjectStorageError.projectNotFound
        }
        // Trashed before it stops being watched or listed, so a failure leaves the project exactly as it was.
        try trashFolder(of: project)
        unregister(id)
    }

    public func moveProject(_ id: ProjectID, to index: Int) {
        guard let from = projects.firstIndex(where: { $0.id == id }) else {
            return
        }
        let project = projects.remove(at: from)
        projects.insert(project, at: min(max(index, 0), projects.count))
        saveRegistry()
    }

    // MARK: - Editing

    /// Applies `body` to a copy of the project, stores new and changed secrets, saves the folder, publishes the result,
    /// and only then deletes the secrets the edit removed. When nothing changed, nothing is written. A failed save
    /// reloads from disk so memory never claims a state the folder does not have, and leaves every secret its files
    /// still reference in place. Secret values loading could not read are read again first, so an edit starts from the
    /// stored values rather than blanks.
    @discardableResult
    public func mutate<Result>(_ id: ProjectID, _ body: (inout ProjectDocument) throws -> Result) throws -> Result {
        reloadProjectSecretsIfUnread(id)
        let (position, old) = try editableProject(id)
        var new = old
        let result = try body(&new)
        guard new != old else {
            return result
        }
        let secrets = SecretChanges(old: Self.secretValues(in: old), new: Self.secretValues(in: new))
        try commit(new, at: position, storing: secrets.stored, deleting: secrets.deleted)
        resetCurrentValues(old: old.allEnvironments, new: new.allEnvironments) { .environment(id, $0) }
        notify(.project(id))
        return result
    }

    /// Writes a document another Mac changed: `mutate`'s save, storing exactly the secret values that came with it,
    /// without dropping current values (as a reload never does) or deleting secrets the change removed (so a deletion
    /// stays recoverable), and without telling the observer. A secret still blank, as one made secret elsewhere arrives,
    /// takes what the Keychain holds, which its values may have brought first (`applySyncedSecrets`).
    func applySynced(_ document: ProjectDocument, storingSecrets secrets: [String: String]) throws {
        isApplyingSync = true
        defer { isApplyingSync = false }
        reloadProjectSecretsIfUnread(document.id)
        var document = document
        if let held = try? configuration.secretStore.secrets(for: document.id) {
            for environment in document.allEnvironments {
                document.updateEnvironment(environment.id) { Self.fillBlankSecrets(in: &$0, from: held) }
            }
        }
        let (position, old) = try editableProject(document.id, forSync: true)
        guard document != old else {
            return
        }
        let current = Self.secretValues(in: old)
        try commit(document, at: position, storing: secrets.filter { current[$0.key] != $0.value }, deleting: [])
    }

    /// Stores secret values another Mac synced, by `SecretKey`, and fills them into the project's copy in memory. No
    /// file holds them, so nothing is written, and the observer is told nothing. Works for a project not listed yet,
    /// whose adoption fills them from the Keychain (`adoptSyncedProject`), since its values may arrive first.
    func applySyncedSecrets(_ secrets: [String: String], in id: ProjectID) throws {
        guard !secrets.isEmpty else {
            return
        }
        try updateSecrets(of: .project(id), storing: secrets, deleting: [])
        guard let position = projects.firstIndex(where: { $0.id == id }), var document = projects[position].document else {
            return
        }
        Self.fillSecretValues(in: &document, from: secrets, keepingMissing: true)
        if document != projects[position].document {
            projects[position].status = .loaded(document)
        }
    }

    /// Writes every file whose encoding differs from what was read, which states the IDs the reader derived for files
    /// that had none. Sync does this before a project's first upload, since a derived ID changes when its file is renamed
    /// or its rows reordered.
    func persistSettledIDs(_ id: ProjectID) throws {
        let (position, document) = try editableProject(id)
        guard let index = indexes[id] else {
            throw ProjectStorageError.projectNotFound
        }
        indexes[id] = try ProjectWriter(root: projects[position].url, trasher: configuration.trasher).save(document, previous: index)
    }

    /// Lists a project another Mac created, in the library's own folder: in `existing`, an unlisted folder there with its
    /// ID (a library list set aside, a copy moved in), or in a new one, as one someone else shares always is: listed only
    /// once saved, and as shared, it's never taken for this person's own. Tells the observer nothing.
    func adoptSyncedProject(
        _ document: ProjectDocument,
        storingSecrets secrets: [String: String],
        sharing: ProjectSharing? = nil,
        reusing existing: URL? = nil
    ) throws {
        guard project(document.id) == nil else {
            throw ProjectStorageError.alreadyInLibrary
        }
        isApplyingSync = true
        defer { isApplyingSync = false }
        // A secret that didn't come along keeps the value this Mac's Keychain still holds, as from a project deleted
        // elsewhere and restored, rather than loading blank.
        var document = document
        if let held = try? configuration.secretStore.secrets(for: document.id) {
            for environment in document.allEnvironments {
                document.updateEnvironment(environment.id) { Self.fillBlankSecrets(in: &$0, from: held) }
            }
        }
        let parent = configuration.defaultProjectsDirectory
        if let existing {
            register(try ProjectReader(root: existing).read(), at: existing)
            try applySynced(document, storingSecrets: secrets)
            return
        }
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let folder = availableFolderURL(for: document.name, in: parent)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        let index: ProjectDiskIndex
        do {
            try updateSecrets(of: .project(document.id), storing: secrets, deleting: [])
            index = try ProjectWriter(root: folder, trasher: configuration.trasher).save(document, previous: ProjectDiskIndex())
        } catch {
            // Leave no half-written folder for the next attempt to step around.
            try? configuration.trasher.trash(folder)
            throw error
        }
        indexes[document.id] = index
        projects.append(LibraryProject(id: document.id, url: folder, status: .loaded(document), sharing: sharing))
        startMonitoring(document.id, at: folder)
        saveRegistry()
    }

    private func notify(_ change: LibraryChange) {
        if !isApplyingSync {
            changeObserver?(change)
        }
    }

    /// A loaded, writable project's position and document. `forSync`, as for another person's change to a project
    /// shared with this one to view only, writes what only this person mayn't: a newer format stays refused, since
    /// rewriting it would drop what this version doesn't understand.
    private func editableProject(_ id: ProjectID, forSync: Bool = false) throws -> (position: Int, document: ProjectDocument) {
        guard let position = projects.firstIndex(where: { $0.id == id }),
              let document = projects[position].document,
              indexes[id] != nil else {
            throw ProjectStorageError.projectNotFound
        }
        if let reason = projects[position].readOnlyReason, !forSync || reason == .newerFormat {
            throw ProjectStorageError.readOnly(reason)
        }
        return (position, document)
    }

    /// Sets this person's own values for `id`'s secret variables, by `SecretKey`, as in a project they may only view:
    /// secret values are each person's, never in the project's files, so this writes none and changes nothing anyone
    /// else sees. Like an edit, it drops the current values it makes stale, and tells the observer, so sync sends them.
    public func setSecretValues(_ values: [String: String], in id: ProjectID) throws {
        guard let position = projects.firstIndex(where: { $0.id == id }), let old = projects[position].document else {
            throw ProjectStorageError.projectNotFound
        }
        if projects[position].isNewerFormat {
            throw ProjectStorageError.readOnly(.newerFormat)
        }
        let secretKeys = Set(Self.secretValues(in: old).keys)
        let changed = values.filter { secretKeys.contains($0.key) }
        var new = old
        Self.fillSecretValues(in: &new, from: changed, keepingMissing: true)
        guard new != old else {
            return
        }
        try updateSecrets(of: .project(id), storing: changed, deleting: [])
        projects[position].status = .loaded(new)
        resetCurrentValues(old: old.allEnvironments, new: new.allEnvironments) { .environment(id, $0) }
        notify(.project(id))
    }

    /// Records how this person holds `id`, someone else's project shared with them, or `nil` once it's their own or gone.
    /// Sync sets it as the share says; it tells the observer nothing.
    func setSharing(_ sharing: ProjectSharing?, for id: ProjectID) {
        guard let position = projects.firstIndex(where: { $0.id == id }), projects[position].sharing != sharing else {
            return
        }
        projects[position].sharing = sharing
        saveRegistry()
    }

    /// Stores new secrets, saves the folder, publishes, then deletes the secrets the folder no longer references, so
    /// memory always matches disk. A failed save reloads from disk instead, leaving every secret the files reference.
    private func commit(_ new: ProjectDocument, at position: Int, storing stored: [String: String], deleting deleted: Set<String>) throws {
        let id = new.id
        guard let index = indexes[id] else {
            throw ProjectStorageError.projectNotFound
        }
        try updateSecrets(of: .project(id), storing: stored, deleting: [])
        do {
            indexes[id] = try ProjectWriter(root: projects[position].url, trasher: configuration.trasher).save(new, previous: index)
        } catch {
            reload(id)
            throw error
        }
        projects[position].status = .loaded(new)
        // The folder no longer references these; a failure here only leaves unused values in the Keychain.
        try? updateSecrets(of: .project(id), storing: [:], deleting: deleted)
    }

    /// Re-reads a project from disk, publishing only a real change.
    public func reload(_ id: ProjectID) {
        guard let position = projects.firstIndex(where: { $0.id == id }) else {
            return
        }
        let url = projects[position].url
        let wasUnavailable = projects[position].document == nil
        if wasUnavailable {
            // The folder, or the disk it's on, may not be the one being watched. Before the read, so no change made during
            // it goes unseen.
            startMonitoring(id, at: url)
        }
        let isReplaced = awaitingRelaunch.note(id, at: url)
        do {
            let result = try ProjectReader(root: url).read(previous: indexes[id])
            guard result.document.id == id else {
                // Secrets and workspace state are keyed by the ID; silently adopting a new one would orphan them.
                setUnavailable(position, "The project's ID changed on disk. Remove it from Reqling and add the folder again.")
                return
            }
            var reloaded = makeLoadedProject(result, url: url)
            reloaded.sharing = projects[position].sharing
            indexes[id] = result.index
            // Issues coming or going matter too, as does another folder in its place: sync holds a project back over either.
            let changed = reloaded.document != projects[position].document || reloaded.issues != projects[position].issues
            if reloaded != projects[position] {
                projects[position] = reloaded
                if wasUnavailable, awaitingRelaunch.contains(id) {
                    lateLoadObserver?(id)
                }
            }
            if changed || isReplaced {
                notify(.project(id))
            }
        } catch {
            setUnavailable(position, error.localizedDescription)
        }
    }

    private func setUnavailable(_ position: Int, _ reason: String) {
        indexes[projects[position].id] = nil
        if projects[position].status != .unavailable(reason) {
            projects[position].status = .unavailable(reason)
        }
    }

    // MARK: - Loading

    private func loadRegistry() {
        let (registry, wasSetAside) = UndecodableFileBackup.decode(Registry.self, at: configuration.registryURL)
        registryWasSetAside = wasSetAside
        for entry in registry?.projects ?? [] where project(entry.id) == nil {
            let url = URL(fileURLWithPath: entry.path, isDirectory: true)
            projects.append(LibraryProject(id: entry.id, url: url, status: .unavailable("It hasn't loaded."), sharing: entry.sharing))
            // As any later read, so a folder that now states another project's ID never takes that project's place.
            reload(entry.id)
        }
        projects.filter { $0.document == nil }.forEach { awaitingRelaunch.insert($0.id) }
    }

    static let unreadableSecretsMessage = "Secret values could not be read from the Keychain."

    /// Fills the project's secret values still blank and drops its Keychain issue, once the Keychain answers. Here
    /// rather than beside `reloadSecretsIfUnread(for:)`, since only this file may write `projects`.
    func reloadProjectSecretsIfUnread(_ id: ProjectID) {
        guard projectsWithUnreadSecrets.contains(id) else {
            return
        }
        guard let position = projects.firstIndex(where: { $0.id == id }), var document = projects[position].document else {
            projectsWithUnreadSecrets.remove(id)
            return
        }
        guard let secrets = try? configuration.secretStore.secrets(for: id) else {
            return
        }
        for environment in document.allEnvironments {
            document.updateEnvironment(environment.id) { Self.fillBlankSecrets(in: &$0, from: secrets) }
        }
        projectsWithUnreadSecrets.remove(id)
        var project = projects[position]
        project.status = .loaded(document)
        project.issues.removeAll { $0.path.isEmpty && $0.message == Self.unreadableSecretsMessage }
        if project != projects[position] {
            projects[position] = project
        }
    }

    /// Builds a loaded project, filling secret values from the store. A loaded project's library ID is always its
    /// document ID, which is also what its secrets and workspace state are keyed by.
    private func makeLoadedProject(_ result: ProjectReader.Result, url: URL) -> LibraryProject {
        var document = result.document
        var issues = result.issues
        let hasSecrets = document.allEnvironments.contains { $0.variables.contains(where: \.isSecret) }
        projectsWithUnreadSecrets.remove(document.id)
        if hasSecrets {
            do {
                let secrets = try configuration.secretStore.secrets(for: document.id)
                Self.fillSecretValues(in: &document, from: secrets, keepingMissing: false)
            } catch {
                projectsWithUnreadSecrets.insert(document.id)
                issues.append(ProjectLoadIssue(path: "", message: Self.unreadableSecretsMessage, losesContent: false))
            }
        }
        return LibraryProject(id: document.id, url: url, status: .loaded(document), issues: issues, isNewerFormat: result.isNewerFormat)
    }

    func updateSecrets(of account: SecretAccount, storing values: [String: String], deleting keys: Set<String>) throws {
        try configuration.secretStore.update(account, storing: values, deleting: keys)
    }

    private func startMonitoring(_ id: ProjectID, at url: URL) {
        awaitingRelaunch.note(id, at: url)
        guard let factory = configuration.monitorFactory else {
            return
        }
        monitors[id]?.stop()
        monitors[id] = factory(url) { [weak self] in
            self?.reload(id)
        }
    }

}
