import Foundation

/// What changed on this Mac, for `ProjectLibrary.changeObserver`.
public enum LibraryChange: Hashable, Sendable {
    /// A project's document, or its load issues, changed: an edit, a reload after an outside change, or one created or
    /// added.
    case project(ProjectID)
    /// Removed from Reqling on this Mac only, its folder kept.
    case removed(ProjectID)
    /// Deleted: its folder moved to the Trash. Says whether it was listed as someone else's, as the list no longer can.
    case deleted(ProjectID, wasShared: Bool)
    case global
    case currentValues
}

/// The library's side of sync, and the folders it names and finds in its projects folder: the entry points that apply
/// another Mac's changes live beside `mutate` in `ProjectLibrary.swift`, since only that file may write `projects`;
/// these need only what it publishes.
extension ProjectLibrary {
    /// `<name>.reqling`, or `<name> 2.reqling` and so on when taken, if only by a listed project whose folder is missing,
    /// which can come back.
    func availableFolderURL(for name: String, in parent: URL) -> URL {
        let sanitized = name
            .replacingOccurrences(of: "/", with: "-")
            .replacingOccurrences(of: ":", with: "-")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let base = sanitized.isEmpty || sanitized.hasPrefix(".") ? "Untitled" : sanitized
        var candidate = parent.appendingPathComponent("\(base).reqling", isDirectory: true)
        var suffix = 2
        let listed = Set(projects.map { $0.url.standardizedFileURL.path.lowercased() })
        while FileManager.default.fileExists(atPath: candidate.path) || listed.contains(candidate.standardizedFileURL.path.lowercased()) {
            candidate = parent.appendingPathComponent("\(base) \(suffix).reqling", isDirectory: true)
            suffix += 1
        }
        return candidate
    }

    /// Drops the secrets and current values kept under `id`, from the project listed with it too. Returns whether there
    /// were any. Tells the observer nothing: they were never that project's.
    func dropKeptValues(of id: ProjectID) throws -> Bool {
        let secrets = try configuration.secretStore.secrets(for: id)
        guard !secrets.isEmpty || currentValues.holdsValues(of: id) else {
            return false
        }
        try configuration.secretStore.setSecrets([:], for: id)
        currentValues.forget(id)
        isApplyingSync = true
        defer { isApplyingSync = false }
        reload(id)
        return true
    }

    /// A folder directly in `parent` that no listed project uses, whose `project.json` states `id`, and that `isWanted`.
    func unlistedFolder(with id: ProjectID, in parent: URL, where isWanted: (URL) -> Bool) -> URL? {
        let listed = Set(projects.map { $0.url.standardizedFileURL.path })
        let children = (try? FileManager.default.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? []
        return children.first { !listed.contains($0.standardizedFileURL.path) && statedID(in: $0) == id && isWanted($0) }
    }

    /// `nil` when its `project.json` can't be read.
    func statedID(in folder: URL) -> ProjectID? {
        guard case .data(let data) = ProjectReader(root: folder).readFile(ProjectLayout.projectFile) else {
            return nil
        }
        return try? ProjectJSON.decode(ProjectFile.self, from: data).id
    }
}
