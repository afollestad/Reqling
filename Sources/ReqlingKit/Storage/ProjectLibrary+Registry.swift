import Foundation

/// The list of projects Reqling knows about, apart from their folders: each one's path, and how it's shared with this
/// person, if it is. Read at launch (`loadRegistry`), and written on every change to the list.
extension ProjectLibrary {
    func saveRegistry() {
        let registry = Registry(projects: projects.map { RegistryEntry(id: $0.id, path: $0.url.path, sharing: $0.sharing) })
        do {
            try FileManager.default.createDirectory(at: configuration.registryURL.deletingLastPathComponent(), withIntermediateDirectories: true)
            try ProjectJSON.encode(registry).write(to: configuration.registryURL, options: .atomic)
        } catch {
            // The registry only lists folders; every project's data is already safe in its own folder.
        }
    }

    static func isSameFolder(_ first: URL, _ second: URL) -> Bool {
        first.standardizedFileURL.resolvingSymlinksInPath().path == second.standardizedFileURL.resolvingSymlinksInPath().path
    }

    /// Refuses a project with no folder to trash: its secrets would be deleted with nothing to put back.
    func deletableProject(_ id: ProjectID) throws -> LibraryProject {
        guard let project = project(id) else {
            throw ProjectStorageError.projectNotFound
        }
        guard hasOwnFolder(project) else {
            throw ProjectStorageError.noFolderToTrash(project.url)
        }
        return project
    }

    /// `false` for a folder that isn't there, or that now states another project's ID: it may be listed as that one's.
    private func hasOwnFolder(_ project: LibraryProject) -> Bool {
        FileManager.default.fileExists(atPath: project.url.path) && (statedID(in: project.url) ?? project.id) == project.id
    }

    func trashFolder(of project: LibraryProject) throws {
        if hasOwnFolder(project) {
            try configuration.trasher.trash(project.url)
        }
    }

    /// Reads each unavailable project again, as when Reqling becomes active: watching a folder that isn't there, or whose
    /// disk isn't, may never say that it came back.
    public func reloadUnavailableProjects() {
        for project in projects where project.document == nil {
            reload(project.id)
        }
    }
}

struct Registry: Codable {
    var projects: [RegistryEntry]
}

struct RegistryEntry: Codable {
    var id: ProjectID
    var path: String
    var sharing: ProjectSharing?
}
