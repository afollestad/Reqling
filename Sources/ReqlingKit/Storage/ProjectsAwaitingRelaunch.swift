import Foundation

/// The projects whose files here may not all be back yet: those that couldn't be loaded at launch, and those whose folder
/// another has replaced since, as putting back a copy does. One being copied into place loads before the rest of its files
/// are there, and nothing says when they are, so what counts a missing file as deleted waits for the next launch.
struct ProjectsAwaitingRelaunch {
    private var ids: Set<ProjectID> = []
    /// Each project's folder by its file number, which a copy put in its place doesn't share, and the folder itself keeps
    /// when moved away and back.
    private var folders: [ProjectID: Int] = [:]

    func contains(_ id: ProjectID) -> Bool {
        ids.contains(id)
    }

    mutating func insert(_ id: ProjectID) {
        ids.insert(id)
    }

    /// Notes the folder at `url` as the one `id` is read from, and whether it replaced another. A reload calls it before
    /// it reads, since a folder replaced during the read would pass for the one read.
    @discardableResult
    mutating func note(_ id: ProjectID, at url: URL) -> Bool {
        guard let number = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.systemFileNumber] as? Int else {
            return false
        }
        let isReplaced = folders[id, default: number] != number
        if isReplaced {
            ids.insert(id)
        }
        folders[id] = number
        return isReplaced
    }

    mutating func forget(_ id: ProjectID) {
        ids.remove(id)
        folders[id] = nil
    }
}
