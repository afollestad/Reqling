import Foundation
import ReqlingScriptProtocol

/// The moving half of a save. Renames run in two phases through `ProjectLayout.syncScratchDirectory`, so swapping two
/// names, or moving an item out of a folder deleted in the same save, never collides or trashes the moved item.
extension ProjectWriter {
    /// An item parked in scratch, with what it takes to put it back if the save fails.
    struct LiftedItem {
        /// `nil` for an environment.
        let nodeID: RequestNodeID?
        /// The folder the item came out of, followed to wherever that folder is when restoring; `nil` when the item
        /// came straight out of `directory` (the top level, or the environments folder).
        let parentID: RequestNodeID?
        let directory: String
        let name: String
        let scratchPath: String
    }

    /// The items whose own name or parent changes in a save, at their paths before it. Descendants of a renamed folder
    /// are not listed: they travel with it.
    struct ChangedItems {
        let nodes: [RequestNodeID: String]
        let environments: [EnvironmentID: String]
    }

    func changedItems(layout: ProjectSaveLayout, previous: ProjectDiskIndex) -> ChangedItems {
        let idsByPath = Dictionary(previous.nodePaths.map { ($0.value, $0.key) }, uniquingKeysWith: { first, _ in first })
        let nodes = previous.nodePaths.filter { id, path in
            guard let desired = layout.nodePaths[id] else {
                return false
            }
            return Self.name(of: path) != Self.name(of: desired) || idsByPath[Self.parent(of: path)] != layout.parentIDs[id]
        }
        let environments = previous.environmentPaths.filter { id, path in layout.environmentPaths[id].map { $0 != path } ?? false }
        return ChangedItems(nodes: nodes, environments: environments)
    }

    /// Lifts every changed item into scratch.
    func liftItems(_ changed: ChangedItems, live: inout LivePaths, lifted: inout [LiftedItem]) throws {
        if !changed.nodes.isEmpty {
            try createDirectory(ProjectLayout.scratchRequestsDirectory)
        }
        // Deepest first, so a child is lifted out before its moving parent re-homes it.
        for (id, path) in changed.nodes.sorted(by: { Self.depth(of: $0.value) > Self.depth(of: $1.value) }) {
            // Requests keep their extension in scratch, so the reader can tell them from folders after a crash.
            let scratchName = isDirectory(path) ? UUID().uuidString : "\(UUID().uuidString).\(ProjectLayout.jsonExtension)"
            let scratchPath = ProjectLayout.join(ProjectLayout.scratchRequestsDirectory, scratchName)
            let folderID = live.folderID(of: id)
            try move(id, from: path, to: scratchPath, in: nil, live: &live)
            lifted.append(LiftedItem(
                nodeID: id,
                parentID: folderID,
                directory: Self.parent(of: path),
                name: Self.name(of: path),
                scratchPath: scratchPath
            ))
        }
        if !changed.environments.isEmpty {
            try createDirectory(ProjectLayout.scratchEnvironmentsDirectory)
        }
        for (id, path) in changed.environments {
            let scratchPath = ProjectLayout.join(ProjectLayout.scratchEnvironmentsDirectory, "\(UUID().uuidString).\(ProjectLayout.jsonExtension)")
            try moveEnvironment(id, from: path, to: scratchPath, live: &live)
            lifted.append(LiftedItem(
                nodeID: nil,
                parentID: nil,
                directory: Self.parent(of: path),
                name: Self.name(of: path),
                scratchPath: scratchPath
            ))
        }
    }

    func trashRemovedItems(layout: ProjectSaveLayout, previous: ProjectDiskIndex, live: inout LivePaths) throws {
        // Outermost first: trashing a folder takes its removed descendants with it.
        let removed = previous.nodePaths
            .filter { layout.nodePaths[$0.key] == nil }
            .sorted { Self.depth(of: $0.value) < Self.depth(of: $1.value) }
        for (id, _) in removed {
            // A removed item may sit inside a folder that was lifted into scratch, so use its live path.
            guard let path = live.path(of: id) else {
                continue
            }
            if exists(path) {
                try trasher.trash(url(path))
            }
            for script in Self.scriptPaths(ofRequestAt: path, phases: live.scripts[id]) where exists(script) {
                try trasher.trash(url(script))
            }
            live.scripts[id] = nil
            live.remove(id)
        }
        for (id, path) in live.environments where layout.environmentPaths[id] == nil {
            if exists(path) {
                try trasher.trash(url(path))
            }
            live.environments[id] = nil
        }
    }

    /// Pre-order, so every folder is in its final place before its children are moved into it. A new one gets its
    /// file, one of `files`, at once: a save that then failed would leave a folder that states no ID, which sync takes for
    /// another.
    func placeNodes(_ nodes: [RequestNode], layout: ProjectSaveLayout, files: [String: Data], live: inout LivePaths) throws {
        for node in nodes {
            guard let desired = layout.nodePaths[node.id] else {
                continue
            }
            let folderID = layout.parentIDs[node.id]
            if let livePath = live.path(of: node.id) {
                if livePath != desired {
                    try move(node.id, from: livePath, to: desired, in: folderID, live: &live)
                }
            } else if node.isFolder {
                try createDirectory(desired)
                let file = ProjectLayout.join(desired, ProjectLayout.folderFile)
                if let data = files[file], !exists(file) {
                    do {
                        try data.write(to: url(file), options: .atomic)
                    } catch {
                        // Only if it's empty.
                        rmdir(url(desired).path)
                        throw error
                    }
                    live.writtenFolders.insert(file)
                }
                live.place(node.id, at: desired, in: folderID)
            }
            if case .folder(let folder) = node {
                try placeNodes(folder.children, layout: layout, files: files, live: &live)
            }
        }
    }

    func placeEnvironments(document: ProjectDocument, layout: ProjectSaveLayout, live: inout LivePaths) throws {
        for environment in document.allEnvironments {
            guard let desired = layout.environmentPaths[environment.id],
                  let livePath = live.environments[environment.id],
                  livePath != desired else {
                continue
            }
            try moveEnvironment(environment.id, from: livePath, to: desired, live: &live)
        }
    }

    /// Puts back whatever a failed save left in scratch, newest first, so a lifted folder is home again before the
    /// children lifted out of it return. An item whose folder went to the Trash stays in scratch, where the reader
    /// recovers it; a name taken in the meantime gets a numbered variant rather than being overwritten.
    func restoreFromScratch(_ lifted: [LiftedItem], live: inout LivePaths) {
        for item in lifted.reversed() where exists(item.scratchPath) {
            let directory: String? = if let parentID = item.parentID { live.path(of: parentID) } else { item.directory }
            guard let directory, isDirectory(directory) else {
                continue
            }
            let path = ProjectLayout.join(directory, availableName(item.name, in: directory))
            if let nodeID = item.nodeID {
                try? move(nodeID, from: item.scratchPath, to: path, in: item.parentID, live: &live)
            } else {
                try? fileManager.moveItem(at: url(item.scratchPath), to: url(path))
            }
        }
    }

    /// Removes the scratch directories once they are empty. One that still holds items after a failed save is kept:
    /// they are the only copy of what was being moved.
    func removeEmptyScratch() {
        let directories = [ProjectLayout.scratchRequestsDirectory, ProjectLayout.scratchEnvironmentsDirectory, ProjectLayout.syncScratchDirectory]
        for directory in directories {
            let path = url(directory).path
            if let names = try? fileManager.contentsOfDirectory(atPath: path), names.isEmpty {
                try? fileManager.removeItem(atPath: path)
            }
        }
    }

    /// Moves a node's file or folder, a request's scripts with it, into the folder `folderID` if that's one of the
    /// project's.
    private func move(
        _ id: RequestNodeID,
        from source: String,
        to destination: String,
        in folderID: RequestNodeID?,
        live: inout LivePaths
    ) throws {
        try fileManager.moveItem(at: url(source), to: url(destination))
        for phase in live.scripts[id] ?? [] {
            let script = ProjectLayout.scriptPath(forRequestAt: source, phase)
            if exists(script) {
                try fileManager.moveItem(at: url(script), to: url(ProjectLayout.scriptPath(forRequestAt: destination, phase)))
            }
        }
        live.place(id, at: destination, in: folderID)
    }

    private func moveEnvironment(_ id: EnvironmentID, from source: String, to destination: String, live: inout LivePaths) throws {
        try fileManager.moveItem(at: url(source), to: url(destination))
        live.environments[id] = destination
    }

    /// `name`, or `<stem>-2.<ext>` and so on when it, or a request's script file beside it, is taken.
    private func availableName(_ name: String, in directory: String) -> String {
        let stem = (name as NSString).deletingPathExtension
        let pathExtension = (name as NSString).pathExtension
        func isTaken(_ candidate: String) -> Bool {
            let path = ProjectLayout.join(directory, candidate)
            guard !exists(path) else {
                return true
            }
            return pathExtension == ProjectLayout.jsonExtension
                && ScriptPhase.allCases.contains { exists(ProjectLayout.scriptPath(forRequestAt: path, $0)) }
        }
        var candidate = name
        var suffix = 2
        while isTaken(candidate) {
            candidate = pathExtension.isEmpty ? "\(stem)-\(suffix)" : "\(stem)-\(suffix).\(pathExtension)"
            suffix += 1
        }
        return candidate
    }

    static func name(of path: String) -> String {
        (path as NSString).lastPathComponent
    }

    static func parent(of path: String) -> String {
        (path as NSString).deletingLastPathComponent
    }

    private static func depth(of path: String) -> Int {
        path.split(separator: "/").count
    }
}
