import Foundation

/// Resolves `ProjectPathReference`s against a project folder and this Mac's recorded local paths.
public struct ProjectPathResolver: Sendable {
    public let projectRoot: URL
    public let localPaths: [LocalPathID: String]
    /// The slots each file the person chose on this Mac was chosen for: a this-Mac-only reference, or a shared path
    /// outside the project's folder and repository (`WorkspaceStateStore.choices(in:)`). Each resolves only there.
    public let choices: [ProjectPathReference: Set<ProjectPathSlot>]
    /// The client certificates someone else has pointed at another host since their files were chosen here
    /// (`WorkspaceStateStore.redirectedCertificates(among:in:)`): those files stay unread, or they'd be presented to it.
    public var redirectedCertificates: Set<CertificateEntryID>
    /// Resolved paths of files used for a client certificate or key in any project (`WorkspaceStateStore.identityFiles`);
    /// see `url(for:in:)`.
    public let identityFiles: Set<String>
    /// The folder no repository at or above may widen a project's shared location to; see `sharesLocation`.
    let homeDirectory: URL

    public init(
        projectRoot: URL,
        localPaths: [LocalPathID: String] = [:],
        choices: [ProjectPathReference: Set<ProjectPathSlot>] = [:],
        redirectedCertificates: Set<CertificateEntryID> = [],
        identityFiles: Set<String> = []
    ) {
        self.init(
            projectRoot: projectRoot,
            localPaths: localPaths,
            choices: choices,
            redirectedCertificates: redirectedCertificates,
            identityFiles: identityFiles,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser
        )
    }

    init(
        projectRoot: URL,
        localPaths: [LocalPathID: String],
        choices: [ProjectPathReference: Set<ProjectPathSlot>] = [:],
        redirectedCertificates: Set<CertificateEntryID> = [],
        identityFiles: Set<String> = [],
        homeDirectory: URL
    ) {
        self.projectRoot = projectRoot
        self.localPaths = localPaths
        self.choices = choices
        self.redirectedCertificates = redirectedCertificates
        self.identityFiles = identityFiles
        self.homeDirectory = homeDirectory
    }

    /// `project`'s resolver, with this Mac's local paths and choices from `workspace`.
    @MainActor
    public init(_ project: LibraryProject, workspace: WorkspaceStateStore) {
        self.init(
            projectRoot: project.url,
            localPaths: workspace.localPaths(in: project.id),
            choices: workspace.choices(in: project.id),
            redirectedCertificates: workspace.redirectedCertificates(among: project.document?.tls.clientCertificates ?? [], in: project.id),
            identityFiles: workspace.identityFiles
        )
    }

    /// The file `slot` reads, or `nil` when it reads none here: a this-Mac-only reference recorded on another Mac, a
    /// shared one that leads outside the project's folder and repository, or either kind chosen here for another slot.
    ///
    /// Whoever shares the project wrote its references, so a `../../.ssh/id_rsa` body, a symlink in the folder that
    /// leads out, or the reference to a file the person chose for another request, would have a request read and send
    /// a file the person never chose for it. A shared path that leaves counts as missing unless the person chose it on
    /// this Mac, and any choice made here counts only in the slot it was made for (`choices`). A file chosen for a
    /// client certificate or key is read only as one (`identityData(for:in:)`), even in a slot it was also chosen for,
    /// except as a CA certificate, as a self-signed one can be both: that's never sent.
    public func url(for reference: ProjectPathReference, in slot: ProjectPathSlot) -> URL? {
        guard let url = identityFileURL(for: reference, in: slot),
              slot == .caCertificates || !identityFiles.contains(Self.canonicalPath(of: url)) else {
            return nil
        }
        return url
    }

    /// The resolved paths of the files `references` reach, as `ProjectWorkspaceState.identityFiles` records them.
    public func resolvedPaths(of references: [PlacedPathReference]) -> Set<String> {
        Set(references.compactMap { identityFileURL(for: $0.reference, in: $0.slot).map(Self.canonicalPath) })
    }

    /// `url(for:in:)`, but reaching client certificate and key files too: for TLS identities, and for describing them.
    public func identityFileURL(for reference: ProjectPathReference, in slot: ProjectPathSlot) -> URL? {
        switch reference {
        case .relative(let path):
            let url = projectRoot.appendingPathComponent(path).standardizedFileURL
            return isAllowed(reference, at: url, in: slot) ? url : nil
        case .local(let id):
            guard isChosen(reference, for: slot) else {
                return nil
            }
            return localPaths[id].map { URL(fileURLWithPath: $0) }
        }
    }

    /// Whether the person chose `reference` on this Mac for `slot`, and for the host it names if it's a certificate's.
    public func isChosen(_ reference: ProjectPathReference, for slot: ProjectPathSlot) -> Bool {
        if case .clientCertificate(let entry) = slot, redirectedCertificates.contains(entry) {
            return false
        }
        return choices[reference]?.contains(slot) == true
    }

    /// A short description of what `slot` reads, for errors and the UI.
    public func describe(_ reference: ProjectPathReference, in slot: ProjectPathSlot) -> String {
        let chosenFor = choices[reference]?.contains(slot) == true ? "host" : "field"
        switch reference {
        case .relative(let path):
            if isAllowed(reference, at: projectRoot.appendingPathComponent(path).standardizedFileURL, in: slot) {
                return "“\(path)”"
            }
            return choices[reference] == nil
                ? "“\(path)” (outside the project’s folder and repository)"
                : "“\(path)” (chosen on this Mac for another \(chosenFor))"
        case .local(let id):
            guard let path = localPaths[id] else {
                return "A file chosen on another Mac"
            }
            return isChosen(reference, for: slot) ? "“\((path as NSString).lastPathComponent)”" : "A file chosen for another \(chosenFor)"
        }
    }

    /// Reads the file `slot` refers to, failing with a description of what is missing.
    public func data(for reference: ProjectPathReference, in slot: ProjectPathSlot) throws(TLSError) -> Data {
        guard let url = url(for: reference, in: slot), let data = try? Data(contentsOfRegularFile: url) else {
            throw .missingFile(describe(reference, in: slot))
        }
        return data
    }

    /// Reads a client certificate's or key's file, which `data(for:in:)` refuses.
    public func identityData(for reference: ProjectPathReference, in slot: ProjectPathSlot) throws(TLSError) -> Data {
        guard let url = identityFileURL(for: reference, in: slot), let data = try? Data(contentsOfRegularFile: url) else {
            throw .missingFile(describe(reference, in: slot))
        }
        return data
    }

    /// A shared path resolves inside the project's folder or repository, and outside only where the person chose it.
    private func isAllowed(_ reference: ProjectPathReference, at url: URL, in slot: ProjectPathSlot) -> Bool {
        isChosen(reference, for: slot) || Self.sharesLocation(url, with: projectRoot, homeDirectory: homeDirectory)
    }

    /// `target` relative to `root`, using `..` segments where needed (`../proto/api.proto`).
    public static func relativePath(from root: URL, to target: URL) -> String {
        let rootComponents = root.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        let targetComponents = target.standardizedFileURL.resolvingSymlinksInPath().pathComponents
        var common = 0
        while common < rootComponents.count, common < targetComponents.count, rootComponents[common] == targetComponents[common] {
            common += 1
        }
        let ups = Array(repeating: "..", count: rootComponents.count - common)
        let path = (ups + targetComponents[common...]).joined(separator: "/")
        return path.isEmpty ? "." : path
    }

    /// Whether `url` lives inside the project folder or the git repository containing it, the places a relative
    /// path keeps working for everyone who clones the project. Symlinks are resolved on both sides first, so a link
    /// inside the folder that leads out counts as outside.
    ///
    /// A repository at or above `homeDirectory` (a dotfiles repository in `~`) doesn't count, or every file in the
    /// home folder would share a location with every project outside a repository of its own.
    public static func sharesLocation(
        _ url: URL,
        with projectRoot: URL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let target = canonicalPath(of: url)
        let root = canonicalPath(of: projectRoot)
        let container = repositoryRoot(atOrAbove: root, below: canonicalPath(of: homeDirectory)) ?? root
        return target == container || target.hasPrefix(container + "/")
    }

    /// Whether `url` sits in a git repository, by the same rule `sharesLocation` widens a shared location with.
    static func isInsideRepository(_ url: URL, homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        repositoryRoot(atOrAbove: canonicalPath(of: url), below: canonicalPath(of: homeDirectory)) != nil
    }

    /// The nearest folder at or above the resolved `start` holding `.git`, stopping short of the resolved `home` and its
    /// ancestors. Views describe file references on every render, so the walk starts from one resolved path, whose
    /// ancestors are real folders, rather than resolving each.
    private static func repositoryRoot(atOrAbove start: String, below home: String) -> String? {
        var candidate = URL(fileURLWithPath: start, isDirectory: true)
        while candidate.pathComponents.count > 1 {
            let path = candidate.path
            if path == home || home.hasPrefix(path + "/") {
                return nil
            }
            if FileManager.default.fileExists(atPath: candidate.appendingPathComponent(".git").path) {
                return path
            }
            candidate.deleteLastPathComponent()
        }
        return nil
    }

    /// `url`'s path with every symlink resolved. `resolvingSymlinksInPath` leaves a path that doesn't exist as it is,
    /// which would compare a missing file under `/var` against a resolved folder under `/private/var`; so the deepest
    /// part that exists is resolved, and the rest appended to it.
    static func canonicalPath(of url: URL) -> String {
        var existing = url.standardizedFileURL
        var missing: [String] = []
        while existing.pathComponents.count > 1, !FileManager.default.fileExists(atPath: existing.path) {
            missing.insert(existing.lastPathComponent, at: 0)
            existing.deleteLastPathComponent()
        }
        var resolved = existing.resolvingSymlinksInPath()
        for component in missing {
            resolved.appendPathComponent(component)
        }
        return resolved.path
    }
}
