import Foundation

/// What a path in a project's folder holds. A link is itself, never what it leads to: a project someone else wrote can
/// hold links to anywhere on this Mac, or to a folder above them, which would never end.
enum ProjectEntryKind {
    case file
    case directory
    /// A link, or a pipe, socket, or device, whose read could block forever.
    case other

    /// `nil` when nothing is there, or it can't be told what is.
    init?(at url: URL) {
        guard let type = try? url.resourceValues(forKeys: [.fileResourceTypeKey]).fileResourceType else {
            return nil
        }
        switch type {
        case .regular: self = .file
        case .directory: self = .directory
        default: self = .other
        }
    }
}

extension Data {
    /// The regular file `url` reaches, links followed. Anything else throws, since reading a pipe or a device could
    /// block forever or never end.
    init(contentsOfRegularFile url: URL) throws {
        let isRegular = try url.resolvingSymlinksInPath().resourceValues(forKeys: [.isRegularFileKey]).isRegularFile
        guard isRegular == true else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: url.path])
        }
        try self.init(contentsOf: url)
    }
}
