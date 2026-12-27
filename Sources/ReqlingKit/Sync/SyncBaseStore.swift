import CryptoKit
import Foundation

/// What sync remembers on this Mac, per iCloud account: for each record, digests of what it last agreed with the
/// server on (never content or secret values), the IDs it lists its items by, and the server's opaque version; which
/// local edits still wait to be sent; and the projects it holds back.
///
/// Kept in `<directory>/<account>/state.json`, whose folder is the account's digest, so one account's bases never meet
/// another's records. The folder is readable by this user only. The person's choices are also kept apart in
/// `choices.json`, written only when they change, so a damaged `state.json` can't bring back a project kept out.
@MainActor
final class SyncBaseStore {
    /// One record as last synced.
    struct Base: Codable, Equatable {
        /// `SyncDigester.fingerprint` of the payload.
        var fingerprint: String
        /// `SyncDigester.tree` of the payload, for a field-by-field merge.
        var tree: OrderedJSONCodable
        /// Each secret's digested key and value, as last synced.
        var secrets: [String: String]
        /// The server's version, opaque; `nil` once the server lost the record, until it's saved again.
        var systemFields: Data?
        /// The record's `ProjectRecordCoder.schemaVersion`; `nil` for one kept before bases noted it, which was 1.
        var schemaVersion: Int?
        /// `true` when someone else saved the server's version (`isOwn(_:)`); `nil` otherwise.
        var isOthers: Bool?
        /// The IDs the payload lists its items in, by key, for `LibrarySync.listingAwaited(_:)`. Kept as they are, since
        /// a digest can't be put back; `nil` where it lists none.
        var orders: [String: [String]]?
        /// Those of `orders` whose own records haven't come to be listed there yet. Judged as the list arrives: one gone
        /// from here later was moved or deleted here.
        var awaited: Set<String>?
    }

    /// An edit not yet confirmed saved: when it was made, and a digest of what it holds, so reconciling an unchanged
    /// edit again keeps its time rather than making it look newer than an edit another Mac made since.
    struct Pending: Codable, Equatable {
        var editedAt: Date
        /// `SyncDigester.fingerprint` of the record queued, or `nil` for a deletion.
        var fingerprint: String?

        var isDeletion: Bool {
            fingerprint == nil
        }
    }

    struct State: Codable, Equatable {
        var bases: [String: Base] = [:]
        var pending: [String: Pending] = [:]
        /// Projects removed from Reqling on this Mac, which a fetch must not bring back.
        var excluded: Set<ProjectID> = []
        /// Projects still in the library that stopped syncing: their zone vanished without a tombstone, their deletion
        /// elsewhere was declined, or they were kept out of a new account.
        var detached: Set<ProjectID> = []
        /// Whether Global and its current values were kept out of a new account.
        var libraryDetached = false
        /// Projects whose records this version can't read yet, held back until a refetch after an update.
        var deferred: Set<ProjectID> = []
        /// Whether a Global record this version can't read was skipped, likewise.
        var libraryDeferred = false
        /// `SyncBaseStore.versions` when something was last deferred, so only an update fetches it all again.
        var deferredAt: String?
        /// Projects whose fetched changes were skipped, to fetch again once they can be taken (`LibrarySync.skip`): while they
        /// were out of scope, or a file of theirs couldn't be read; or personal values for one that takes none, which may be
        /// for someone else's project with its ID (`canApplyPersonal`).
        var unreadProjects: Set<ProjectID> = []
        /// The names of the zones with a fetched change this Mac couldn't take, until each arrives whole again
        /// (`LibrarySync.noteSkipped`).
        var skippedZones: Set<String> = []
        /// Projects another Mac deleted on purpose.
        var tombstones: Set<ProjectID> = []
        /// Projects deleted here whose tombstone must be saved before their zone is deleted.
        var outgoingTombstones: Set<ProjectID> = []
        /// Projects whose tombstone is saved and whose zone still has to be deleted.
        var outgoingZoneDeletions: Set<ProjectID> = []
        /// Projects another Mac deleted several at once, waiting for the person to confirm.
        var awaitingConfirmation: [ProjectID] = []
        /// Records iCloud refused as too large, by the fingerprint refused, so the same content isn't sent again.
        var tooLarge: [String: String] = [:]
        /// The projects other people share with this account, as their shares say (shared coordinator only): kept here as
        /// well as in the library's list, since a share is accepted before its project arrives.
        var shares: [ProjectID: ProjectSharing] = [:]
        /// Shared projects this account is leaving, whose share deletion must outlive a quit.
        var leaving: Set<ProjectID> = []
        /// Shared projects whose copy here gives way whole to the server's at their next whole fetch, after a change
        /// went out that their share no longer allowed.
        var replacing: Set<ProjectID> = []
        /// Each shared project's folder in Reqling's own (shared coordinator only), since a folder of one of this person's
        /// own with its ID may be kept beside it. Missing for one last listed before Reqling noted it.
        var folders: [ProjectID: NotedFolder] = [:]
        /// The projects of this person's own that fetches found in their database, synced here or not (own coordinator only);
        /// `nil` until a whole one says. `LibrarySync.holdsOwn(_:)` adds what this Mac sent.
        var ownZones: Set<ProjectID>?
        /// The share of each project this account shares, as its last fetch said (own coordinator only).
        var ownedShares: [ProjectID: OwnedShare] = [:]
        /// The last base of what a project's zone held of this person's before it went to `personal`: an environment's
        /// before its secrets were cleared, current values' before they were deleted. A Mac before `personal` that
        /// writes them again saw this version last, so its write merges over it (`LibrarySync.mergeLegacy`).
        var legacyBases: [String: Base] = [:]
        /// The transport's own state (`CKSyncEngine.State.Serialization`), saved only once what it covers is applied.
        var transportState: Data?
        /// Whether some fetched change couldn't be applied, so everything must be fetched again; cleared only once a whole
        /// fetch is applied.
        var needsRefetch = false
        /// How far this Mac's clock runs ahead of the server's, as the latest save measured it, so a merge weighs this
        /// Mac's edit times on the server's clock, as the server caps another Mac's (`SyncRecord.trustedEditedAt`).
        var clockSkew: TimeInterval = 0
        /// A digest of a fixed text, to tell whether the bases were made with the key in use.
        var keyCheck: String?
        /// Whether the copy taken before syncing starts from no bases was made, so a quit midway doesn't retake it from
        /// what was half merged. Losing the bases, as a reset or a lost key does, loses it too.
        var backedUp = false

        init() {}

        /// Each field on its own, so damage to one, such as the bases, doesn't lose which projects are held back.
        init(from decoder: any Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            func field<T: Decodable>(_ key: CodingKeys, _ fallback: T) -> T {
                (try? container.decodeIfPresent(T.self, forKey: key)) ?? fallback
            }
            bases = field(.bases, [:])
            pending = field(.pending, [:])
            excluded = field(.excluded, [])
            detached = field(.detached, [])
            libraryDetached = field(.libraryDetached, false)
            deferred = field(.deferred, [])
            libraryDeferred = field(.libraryDeferred, false)
            deferredAt = field(.deferredAt, nil)
            unreadProjects = field(.unreadProjects, [])
            skippedZones = field(.skippedZones, [])
            tombstones = field(.tombstones, [])
            outgoingTombstones = field(.outgoingTombstones, [])
            outgoingZoneDeletions = field(.outgoingZoneDeletions, [])
            awaitingConfirmation = field(.awaitingConfirmation, [])
            tooLarge = field(.tooLarge, [:])
            shares = field(.shares, [:])
            leaving = field(.leaving, [])
            replacing = field(.replacing, [])
            folders = field(.folders, [:])
            ownZones = field(.ownZones, nil)
            ownedShares = field(.ownedShares, [:])
            legacyBases = field(.legacyBases, [:])
            transportState = field(.transportState, nil)
            needsRefetch = field(.needsRefetch, false)
            clockSkew = field(.clockSkew, 0)
            keyCheck = field(.keyCheck, nil)
            backedUp = field(.backedUp, false)
        }

        /// Takes every field `choices` keeps from it.
        mutating func adopt(_ choices: State) {
            excluded = choices.excluded
            detached = choices.detached
            libraryDetached = choices.libraryDetached
            tombstones = choices.tombstones
            outgoingTombstones = choices.outgoingTombstones
            outgoingZoneDeletions = choices.outgoingZoneDeletions
            awaitingConfirmation = choices.awaitingConfirmation
            shares = choices.shares
            leaving = choices.leaving
        }

        /// The person's choices and promises still to keep, without anything a lost key or a damaged file invalidates.
        var choices: State {
            var kept = State()
            kept.excluded = excluded
            kept.detached = detached
            kept.libraryDetached = libraryDetached
            kept.tombstones = tombstones
            kept.outgoingTombstones = outgoingTombstones
            kept.outgoingZoneDeletions = outgoingZoneDeletions
            kept.awaitingConfirmation = awaitingConfirmation
            kept.shares = shares
            kept.leaving = leaving
            return kept
        }
    }

    let directory: URL
    let digester: SyncDigester
    private(set) var state: State
    private var isDirty = false
    /// The choices `choices.json` holds.
    private var savedChoices: State?

    /// This version's project format and sync schema, which a record must not exceed to be read.
    static let versions = "\(ProjectDocument.currentFormatVersion).\(ProjectRecordCoder.schemaVersion)"

    /// Opens `account`'s state under `directory`: empty when there's none, and only the person's choices when it can't be
    /// read, after setting the file aside.
    init(directory: URL, account: String, key: SymmetricKey) {
        self.directory = directory.appendingPathComponent(Self.folderName(for: account), isDirectory: true)
        digester = SyncDigester(key: key)
        let choices = UndecodableFileBackup.decode(State.self, at: self.directory.appendingPathComponent("choices.json"))
        let agreed = UndecodableFileBackup.decode(State.self, at: self.directory.appendingPathComponent("state.json"))
        savedChoices = choices.value?.choices
        state = agreed.value ?? State()
        // The choices file is written first and decoded on its own, so it holds the choices last made.
        if let savedChoices {
            state.adopt(savedChoices)
        }
        isDirty = choices.wasSetAside || agreed.wasSetAside
        // Bases made with a lost key match nothing, which would make every field look changed here and this Mac's copy
        // win them all; without bases, a merge keeps both sides' items and takes the server's values instead.
        let check = digester.digest("key-check")
        if state.keyCheck != check {
            state = state.choices
            state.keyCheck = check
            isDirty = true
        }
    }

    /// Whether this is the state of `account`, which the folder's name tells without the state naming it.
    func belongs(to account: String) -> Bool {
        directory.lastPathComponent == Self.folderName(for: account)
    }

    /// The account's folder name: a hash of its identifier, so the folder doesn't name it. Unkeyed, so losing the digest
    /// key reads as the same account starting over (`State.keyCheck`) rather than as a different one.
    static func folderName(for account: String) -> String {
        SHA256.hash(data: Data(("reqling-account:" + account).utf8)).prefix(16).map { String(format: "%02x", $0) }.joined()
    }

    // MARK: - Reading

    func base(_ id: SyncRecordID) -> Base? {
        state.bases[id.description]
    }

    /// The digest tree of the folder ID `id` was last synced under, a null's at the top level; `nil` for an environment, or
    /// what never synced.
    func parentDigest(of id: SyncRecordID) -> OrderedJSON? {
        guard case .object(let members)? = base(id)?.tree.json else {
            return nil
        }
        let key = digester.digest("key:parentID")
        return members.first { $0.key == key }?.value
    }

    func legacyBase(_ id: SyncRecordID) -> Base? {
        state.legacyBases[id.description]
    }

    func baseIDs(in zone: SyncZone) -> [SyncRecordID] {
        let prefix = zone.name + "/"
        return state.bases.keys.filter { $0.hasPrefix(prefix) }.map { SyncRecordID(zone: zone, name: String($0.dropFirst(prefix.count))) }
    }

    /// Every zone with a record synced here.
    var syncedZones: Set<SyncZone> {
        Set(state.bases.keys.compactMap { $0.split(separator: "/").first.flatMap { SyncZone(name: String($0)) } })
    }

    func hasBases(in zone: SyncZone) -> Bool {
        let prefix = zone.name + "/"
        return state.bases.keys.contains { $0.hasPrefix(prefix) }
    }

    func pending(_ id: SyncRecordID) -> Pending? {
        state.pending[id.description]
    }

    func pendingEdit(_ id: SyncRecordID) -> Date? {
        state.pending[id.description]?.editedAt
    }

    /// Whether this account saved `record`. One iCloud names no one for counts, unless it's in a project's own zone while
    /// that's shared.
    func isOwn(_ record: SyncRecord) -> Bool {
        switch (record.savedBy, record.id.zone) {
        case (.currentUser, _): true
        case (.account(let name), _): belongs(to: name)
        case (nil, .project(let project)): state.ownedShares[project] == nil
        case (nil, _): true
        }
    }

    // MARK: - Writing

    /// Changes the state. Marked changed without comparing, since comparing the whole state on every record would make
    /// applying a large project quadratic.
    func update(_ body: (inout State) -> Void) {
        body(&state)
        isDirty = true
    }

    /// Records `record` as what this Mac and the server now agree on: one the server sent, or this Mac's own, `isSaved` there.
    func setBase(from record: SyncRecord, keepingSecretsIfUnsent: Bool = true, isSaved: Bool = false) {
        let key = record.id.description
        let previous = state.bases[key]
        let secrets = record.secrets.map(secretDigests) ?? (keepingSecretsIfUnsent ? previous?.secrets ?? [:] : [:])
        if record.type == .environment, secrets.isEmpty, let previous, !previous.secrets.isEmpty {
            state.legacyBases[key] = previous
        }
        state.bases[key] = Base(
            fingerprint: digester.fingerprint(record.payload),
            tree: OrderedJSONCodable(digester.tree(record.payload)),
            secrets: secrets,
            systemFields: record.systemFields ?? previous?.systemFields,
            schemaVersion: record.schemaVersion,
            isOthers: isOwn(record) ? nil : true,
            orders: ProjectRecordCoder.orders(in: record),
            awaited: awaited(by: record, isSaved: isSaved)
        )
        if let parent = ProjectRecordCoder.parentID(of: record) {
            state.bases[parent.description]?.awaited?.remove(record.id.name)
        }
        state.tooLarge[key] = nil
        isDirty = true
    }

    /// More, which someone who shares the project can make up, could fill the record until no edit of it fits iCloud's
    /// limit, so a list of more awaits none.
    static let awaitedLimit = 1000

    /// What `record` lists that's still to come. One listed elsewhere until now is, too, since the order can come before
    /// the moved item's own record; what this Mac's own save lists anew is here.
    private func awaited(by record: SyncRecord, isSaved: Bool) -> Set<String>? {
        guard let orders = ProjectRecordCoder.orders(in: record) else {
            return nil
        }
        let previous = base(record.id)
        let known = Set((previous?.orders ?? [:]).values.joined())
        let parent = digester.tree(record.type == .project ? .null : .string(record.id.name))
        let awaited = Set(orders.values.joined().filter { name in
            // Written any other way, no record's name ever matches it.
            guard RequestNodeID(string: name)?.description == name else {
                return false
            }
            if known.contains(name) || isSaved {
                return previous?.awaited?.contains(name) == true
            }
            let id = SyncRecordID(zone: record.id.zone, name: name)
            return base(id) == nil || parentDigest(of: id).map { $0 != parent } == true
        })
        return awaited.isEmpty || awaited.count > Self.awaitedLimit ? nil : awaited
    }

    func removeBase(_ id: SyncRecordID) {
        if case .project = id.zone, id.name.hasPrefix(SyncRecordID.currentValuesPrefix), let previous = state.bases[id.description] {
            state.legacyBases[id.description] = previous
        }
        state.bases[id.description] = nil
        isDirty = true
    }

    /// Notes that the server lost `id`, which this Mac sends again. What was agreed on stays, since another Mac may
    /// restore the record first, and merging with no base would take its copy over an edit here.
    func noteLost(_ id: SyncRecordID) {
        let key = id.description
        state.bases[key]?.systemFields = nil
        state.bases[key]?.secrets = [:]
        state.bases[key]?.isOthers = nil
        isDirty = true
    }

    /// Drops everything kept for `zone`'s records. `keepingEdits` keeps when each edit still to send was made, for one that
    /// goes out again.
    func forget(_ zone: SyncZone, keepingEdits: Bool = false) {
        let prefix = zone.name + "/"
        state.bases = state.bases.filter { !$0.key.hasPrefix(prefix) }
        state.pending = state.pending.filter { !$0.key.hasPrefix(prefix) || (keepingEdits && $0.value.fingerprint != nil) }
        state.tooLarge = state.tooLarge.filter { !$0.key.hasPrefix(prefix) }
        state.legacyBases = state.legacyBases.filter { !$0.key.hasPrefix(prefix) }
        state.skippedZones.remove(zone.name)
        isDirty = true
    }

    /// Notes an edit to send: a new time only when what it holds changed since it was queued.
    func notePending(_ id: SyncRecordID, fingerprint: String?, at date: Date) {
        let key = id.description
        if let existing = state.pending[key], existing.fingerprint == fingerprint {
            return
        }
        state.pending[key] = Pending(editedAt: date, fingerprint: fingerprint)
        isDirty = true
    }

    func clearPending(_ id: SyncRecordID) {
        guard state.pending[id.description] != nil else {
            return
        }
        state.pending[id.description] = nil
        isDirty = true
    }

    func secretDigests(_ secrets: [String: String]) -> [String: String] {
        Dictionary(uniqueKeysWithValues: secrets.map { (digester.digest("secret-key:" + $0.key), digester.digest("secret:" + $0.value)) })
    }

    /// Writes the state if it changed, readable by this user only. A write that fails is retried with the next one;
    /// what's lost meanwhile is redone by the next reconcile against the bases still on disk.
    func save() {
        guard isDirty else {
            return
        }
        do {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let choices = state.choices
            if choices != savedChoices {
                try write(choices, to: "choices.json")
                savedChoices = choices
            }
            try write(state, to: "state.json")
            isDirty = false
        } catch {
            // Kept dirty, so the next save tries again.
        }
    }

    private func write(_ state: State, to name: String) throws {
        let url = directory.appendingPathComponent(name)
        try JSONEncoder().encode(state).write(to: url, options: [.atomic])
        try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
    }

    /// Drops what this Mac knew of the account's server, as after its data was deleted from iCloud: a cache, so it goes
    /// for good rather than to the Trash. Which projects and whether Global stay out of the account are the person's
    /// choices, so they stay.
    func reset() {
        var kept = State()
        kept.excluded = state.excluded
        kept.detached = state.detached
        kept.libraryDetached = state.libraryDetached
        kept.shares = state.shares
        kept.leaving = state.leaving
        // The backup is the person's safety net, not a cache of the server's, so it stays.
        let names = (try? FileManager.default.contentsOfDirectory(atPath: directory.path)) ?? []
        for name in names where name != Self.backupFolderName {
            try? FileManager.default.removeItem(at: directory.appendingPathComponent(name))
        }
        state = kept
        savedChoices = nil
        isDirty = true
        save()
    }

    /// The projects that synced with the account whose state is in `folder`, read without opening it, as for an
    /// account no longer signed in.
    static func syncedProjects(in folder: URL) -> Set<ProjectID> {
        guard let data = try? Data(contentsOf: folder.appendingPathComponent("state.json")),
              let state = try? JSONDecoder().decode(State.self, from: data) else {
            return []
        }
        return Set(state.bases.keys.compactMap { key in
            guard case .project(let id)? = key.split(separator: "/").first.flatMap({ SyncZone(name: String($0)) }) else {
                return nil
            }
            return id
        })
    }

    /// Whether syncing starts from no bases, unbacked: an account's first sync on this Mac, or the first after its bases
    /// were lost, before which `LibrarySync` backs up, since a merge without bases takes the server's values.
    var isFirstSync: Bool {
        !state.backedUp
    }

    /// The folder in an account's that holds the copy made before its first sync (`LibrarySync.backUp`).
    static let backupFolderName = "Backup"
}

/// `OrderedJSON` stored as its JSON text.
struct OrderedJSONCodable: Codable, Equatable {
    let json: OrderedJSON

    init(_ json: OrderedJSON) {
        self.json = json
    }

    init(from decoder: any Decoder) throws {
        let text = try decoder.singleValueContainer().decode(String.self)
        json = try OrderedJSONParser.parse(text)
    }

    func encode(to encoder: any Encoder) throws {
        var container = encoder.singleValueContainer()
        try container.encode(json.prettyPrinted())
    }
}

extension SyncBaseStore {
    struct NotedFolder: Codable, Equatable {
        let name: String
        /// Finds it again once renamed (`SyncScope.fileNumber(of:)`).
        let number: UInt64
    }
}
