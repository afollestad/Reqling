import Foundation
import ReqlingScriptProtocol

/// Saves a `ProjectDocument` by reconciling the folder against the last-known `ProjectDiskIndex`: renamed and moved
/// items are moved on disk (so git sees renames, not delete-and-add), removed items go to the Trash, and only files
/// whose content changed are rewritten.
///
/// Every check that can refuse a save runs before the first disk change: no target may be, or sit inside, an entry the
/// reader could not load; no file about to be overwritten may differ from the bytes last read; and no new file's path
/// may be taken by anything this save does not move away. Moves are two-phase (`ProjectWriter+Moves.swift`), and a
/// save that fails part-way puts its scratch items back before rethrowing.
struct ProjectWriter {
    let root: URL
    let trasher: any FileTrashing
    let fileManager = FileManager.default

    init(root: URL, trasher: any FileTrashing) {
        self.root = root
        self.trasher = trasher
    }

    /// Writes `document` and returns the index describing the folder afterwards.
    func save(_ document: ProjectDocument, previous: ProjectDiskIndex) throws -> ProjectDiskIndex {
        var layout = ProjectSaveLayout(previous: previous)
        let requests = ProjectLayout.requestsDirectory
        let rootOrder = layout.assignChildren(document.items, parentPath: requests, previousPath: requests)
        layout.assignEnvironments(document.environments, defaultID: document.defaultEnvironment.id)
        let scripts = plannedScripts(document, layout: layout, previous: previous)
        let files = try plannedFiles(document, layout: layout, rootOrder: rootOrder, previous: previous) + scripts.files
        let untracked = layout.projectedUntrackedPaths()
        try checkTargets(files, layout: layout, untracked: untracked)
        try checkFolders(of: files, previous: previous)
        try checkUnchangedOnDisk(files, previous: previous)
        try checkUnchangedOnDisk(scripts.removals, previous: previous)
        let changed = changedItems(layout: layout, previous: previous)
        let vacated = vacatedPaths(changed: changed, layout: layout, previous: previous)
            .union(scripts.removals.map { $0.source.lowercased() })
        try checkNewFilesHaveRoom(files, vacating: vacated, previous: previous)

        var live = LivePaths(nodes: previous.nodePaths, environments: previous.environmentPaths, scripts: Self.trackedScripts(in: previous))
        var lifted: [LiftedItem] = []
        defer {
            removeEmptyScratch()
        }
        do {
            try liftItems(changed, live: &live, lifted: &lifted)
            try trashRemovedItems(layout: layout, previous: previous, live: &live)
            try createDirectory(ProjectLayout.requestsDirectory)
            try createDirectory(ProjectLayout.environmentsDirectory)
            let folderFiles = files.filter { $0.source == nil && Self.name(of: $0.path) == ProjectLayout.folderFile }
            let newFolders = Dictionary(folderFiles.map { ($0.path, $0.data) }) { first, _ in first }
            try placeNodes(document.items, layout: layout, files: newFolders, live: &live)
            try placeEnvironments(document: document, layout: layout, live: &live)
            try trashEmptiedScripts(scripts.removals, live: &live)
        } catch {
            restoreFromScratch(lifted, live: &live)
            throw error
        }
        var next = try write(files, layout: layout, previous: previous, skipping: live.writtenFolders)
        next.untrackedPaths = untracked
        next.orders[ProjectLayout.requestsDirectory] = rootOrder
        for (folderID, order) in layout.childOrder {
            if let path = layout.nodePaths[folderID] {
                next.orders[path] = order
            }
        }
        return next
    }

    // MARK: - Planning

    private func plannedFiles(
        _ document: ProjectDocument,
        layout: ProjectSaveLayout,
        rootOrder: [String],
        previous: ProjectDiskIndex
    ) throws -> [PlannedFile] {
        let projectFile = ProjectFile(
            formatVersion: document.formatVersion,
            id: document.id,
            name: document.name,
            environmentOrder: document.environments.map(\.id),
            rootOrder: rootOrder,
            auth: document.auth,
            tls: document.tls,
            grpc: document.grpc
        )
        var files = [PlannedFile(path: ProjectLayout.projectFile, data: try ProjectJSON.encode(projectFile), source: ProjectLayout.projectFile)]
        var defaultEnvironment = document.defaultEnvironment
        defaultEnvironment.name = RequestEnvironment.defaultName
        for environment in [defaultEnvironment] + document.environments {
            guard let path = layout.environmentPaths[environment.id] else {
                continue
            }
            files.append(PlannedFile(path: path, data: try ProjectJSON.encode(environment), source: previous.environmentPaths[environment.id]))
        }
        try appendNodeFiles(document.items, layout: layout, previous: previous, to: &files)
        return files
    }

    private func appendNodeFiles(
        _ nodes: [RequestNode],
        layout: ProjectSaveLayout,
        previous: ProjectDiskIndex,
        to files: inout [PlannedFile]
    ) throws {
        for node in nodes {
            guard let path = layout.nodePaths[node.id] else {
                continue
            }
            let source = previous.nodePaths[node.id]
            switch node {
            case .request(let request):
                files.append(PlannedFile(path: path, data: try ProjectJSON.encode(request), source: source))
            case .folder(let folder):
                let folderFile = FolderFile(
                    id: folder.id,
                    name: folder.name,
                    order: layout.childOrder[folder.id] ?? [],
                    auth: folder.auth,
                    inheritScripts: folder.runsInheritedScripts
                )
                files.append(PlannedFile(
                    path: ProjectLayout.join(path, ProjectLayout.folderFile),
                    data: try ProjectJSON.encode(folderFile),
                    source: source.map { ProjectLayout.join($0, ProjectLayout.folderFile) }
                ))
                try appendNodeFiles(folder.children, layout: layout, previous: previous, to: &files)
            }
        }
    }

    // MARK: - Checks

    /// Refuses to write over, or into, an entry the reader could not load. Compared case-insensitively, as the default
    /// APFS volume resolves names, against where those entries will be after this save's folder moves.
    private func checkTargets(_ files: [PlannedFile], layout: ProjectSaveLayout, untracked: Set<String>) throws {
        let entries = Dictionary(untracked.map { ($0.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })
        guard !entries.isEmpty else {
            return
        }
        for target in files.map(\.path) + layout.nodePaths.values {
            if let blocking = Self.nearest(to: target.lowercased(), in: { entries[$0] }) {
                throw ProjectStorageError.unreadableFileInTheWay(blocking)
            }
        }
    }

    /// Refuses to save while a link stands in for one of the project's folders, since a write, a move, or the Trash would
    /// follow it out of the project.
    private func checkFolders(of files: [PlannedFile], previous: ProjectDiskIndex) throws {
        let entries = files.map(\.path) + files.compactMap(\.source) + previous.nodePaths.values + previous.environmentPaths.values
        let folders = Set(entries.map(Self.parent(of:))).union([
            ProjectLayout.requestsDirectory, ProjectLayout.environmentsDirectory,
            ProjectLayout.syncScratchDirectory, ProjectLayout.scratchRequestsDirectory, ProjectLayout.scratchEnvironmentsDirectory
        ])
        // The project's own folder may be a link: that's where the person keeps it.
        for folder in folders.sorted() where !folder.isEmpty && ProjectEntryKind(at: url(folder)) == .other {
            throw ProjectStorageError.unreadableFileInTheWay(folder)
        }
    }

    /// Refuses to overwrite a file whose bytes changed since they were read: the change monitor has not delivered that
    /// edit yet, and the reload that follows the failed save picks it up instead of losing it.
    private func checkUnchangedOnDisk(_ files: [PlannedFile], previous: ProjectDiskIndex) throws {
        for file in files where !file.isUnchanged(in: previous) {
            guard let source = file.source, let expected = previous.diskContents[source] else {
                continue
            }
            guard (try? Data(contentsOf: url(source))) == expected else {
                throw ProjectStorageError.changedOnDisk(source)
            }
        }
    }

    /// Refuses a new file whose path is already taken, unless what is there is tracked and this save moves it away or
    /// trashes it: anything else arrived after the last read, and an atomic write would replace it.
    private func checkNewFilesHaveRoom(_ files: [PlannedFile], vacating vacated: Set<String>, previous: ProjectDiskIndex) throws {
        for file in files where !file.isUnchanged(in: previous) && file.source.flatMap({ previous.diskContents[$0] }) == nil {
            guard exists(file.path) else {
                continue
            }
            guard Self.nearest(to: file.path.lowercased(), in: { vacated.contains($0) ? $0 : nil }) != nil else {
                throw ProjectStorageError.changedOnDisk(file.path)
            }
        }
    }

    /// The current, lower-cased paths of every tracked item this save lifts out or trashes; their contents, and a
    /// request's scripts, go with them.
    private func vacatedPaths(changed: ChangedItems, layout: ProjectSaveLayout, previous: ProjectDiskIndex) -> Set<String> {
        let removedNodes = previous.nodePaths.filter { layout.nodePaths[$0.key] == nil }
        let removedEnvironments = previous.environmentPaths.filter { layout.environmentPaths[$0.key] == nil }.values
        let tracked = Self.trackedScripts(in: previous)
        let scripts = (Array(changed.nodes) + Array(removedNodes)).flatMap { id, path in Self.scriptPaths(ofRequestAt: path, phases: tracked[id]) }
        let items = Array(changed.nodes.values) + Array(changed.environments.values) + Array(removedNodes.values) + removedEnvironments
        return Set((items + scripts).map { $0.lowercased() })
    }

    // MARK: - Writing

    private func write(
        _ files: [PlannedFile],
        layout: ProjectSaveLayout,
        previous: ProjectDiskIndex,
        skipping written: Set<String>
    ) throws -> ProjectDiskIndex {
        var next = ProjectDiskIndex(nodePaths: layout.nodePaths, environmentPaths: layout.environmentPaths)
        // Orders first: an item renamed by now would read as moved to the end, were the save to fail before its folder's.
        for file in files.filter(\.holdsOrder) + files.filter({ !$0.holdsOrder }) {
            next.contents[file.path] = file.data
            let tracked = file.source.flatMap { previous.diskContents[$0] }
            if file.isUnchanged(in: previous) {
                next.diskContents[file.path] = tracked
                continue
            }
            if written.contains(file.path) {
                next.diskContents[file.path] = file.data
                continue
            }
            // Checked up front already; this catches only a file that appeared while the save was moving items.
            if tracked == nil, exists(file.path) {
                throw ProjectStorageError.changedOnDisk(file.path)
            }
            try file.data.write(to: url(file.path), options: .atomic)
            next.diskContents[file.path] = file.data
        }
        return next
    }

    // MARK: - Paths

    /// What `entry` holds for `path` or the nearest folder around it that it holds one for.
    private static func nearest(to path: String, in entry: (String) -> String?) -> String? {
        var path = path
        while !path.isEmpty {
            if let found = entry(path) {
                return found
            }
            path = parent(of: path)
        }
        return nil
    }

    func createDirectory(_ relativePath: String) throws {
        try fileManager.createDirectory(at: url(relativePath), withIntermediateDirectories: true)
    }

    func isDirectory(_ relativePath: String) -> Bool {
        ProjectEntryKind(at: url(relativePath)) == .directory
    }

    func exists(_ relativePath: String) -> Bool {
        fileManager.fileExists(atPath: url(relativePath).path)
    }

    func url(_ relativePath: String) -> URL {
        root.appendingPathComponent(relativePath)
    }
}

/// A file a save produces, and where its current version is before anything moves (`nil` for a new file).
struct PlannedFile {
    let path: String
    let data: Data
    let source: String?

    var holdsOrder: Bool {
        [ProjectLayout.projectFile, ProjectLayout.folderFile].contains(ProjectWriter.name(of: path))
    }

    /// Whether the file's content matches what was read, so writing it would change nothing that Reqling models.
    func isUnchanged(in previous: ProjectDiskIndex) -> Bool {
        source.map { previous.contents[$0] == data } ?? false
    }
}

/// Where each tracked item is on disk at this point of a save, updated as items move. Each node is kept by its name in
/// the folder that holds it, so what's in a folder that moves, or goes to the Trash, needs no update of its own.
struct LivePaths {
    private struct Place {
        /// `nil` in a directory that isn't a folder of the project's, such as `requests` or scratch, which `name` then
        /// starts with.
        let folderID: RequestNodeID?
        let name: String
    }

    private var places: [RequestNodeID: Place] = [:]
    var environments: [EnvironmentID: String]
    /// The phases whose script file sits beside each request's JSON, which move and go to the Trash with it.
    var scripts: [RequestNodeID: Set<ScriptPhase>]
    /// The files of the folders this save made, already written.
    var writtenFolders: Set<String> = []

    init(nodes: [RequestNodeID: String], environments: [EnvironmentID: String], scripts: [RequestNodeID: Set<ScriptPhase>]) {
        self.environments = environments
        self.scripts = scripts
        let idsByPath = Dictionary(nodes.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        for (id, path) in nodes {
            place(id, at: path, in: idsByPath[ProjectWriter.parent(of: path)])
        }
    }

    /// `nil` once the node, or a folder it's in, is gone.
    func path(of id: RequestNodeID) -> String? {
        guard var place = places[id] else {
            return nil
        }
        var path = place.name
        while let folderID = place.folderID {
            guard let folder = places[folderID] else {
                return nil
            }
            path = ProjectLayout.join(folder.name, path)
            place = folder
        }
        return path
    }

    func folderID(of id: RequestNodeID) -> RequestNodeID? {
        places[id]?.folderID
    }

    /// Notes that a node is at `path` now, in the folder `folderID` if that's one of the project's.
    mutating func place(_ id: RequestNodeID, at path: String, in folderID: RequestNodeID?) {
        places[id] = Place(folderID: folderID, name: folderID == nil ? path : ProjectWriter.name(of: path))
    }

    mutating func remove(_ id: RequestNodeID) {
        places[id] = nil
    }
}
