import CryptoKit
import Foundation
import Observation

/// Syncs the projects in Reqling's own folder, Global, and this person's secret and current values through the
/// transport (`CloudKitSyncTransport` in the app), keeping each project folder the source of truth on each Mac.
///
/// Outgoing, every change this Mac makes (`ProjectLibrary.changeObserver`) is compared, record by record, against
/// what was last synced (`SyncBaseStore`), and what differs is queued; records are built only as they're sent.
/// Incoming, a zone is applied once its fetch completes, merged field by field (`SyncJSONMerge`) with any edit here
/// that isn't sent yet, and written through the library's sync entry points, which never report it back.
@MainActor
@Observable
public final class LibrarySync {
    public internal(set) var status: SyncStatus = .off
    /// What went wrong with particular items, in words for Settings.
    public internal(set) var issues: [String] = []
    /// Who each project this account shares reaches, mirrored from what sync keeps, which the sidebar can't observe
    /// (`transport(didUpdateShareOf:to:)`).
    public internal(set) var sharedByYou: [ProjectID: ShareAudience] = [:]

    @ObservationIgnored let role: SyncRole
    /// The coordinator for projects other people share with this account, over the shared database; `nil` without a
    /// shared transport, as in most tests, and in that coordinator itself.
    @ObservationIgnored private(set) var sharedSync: LibrarySync?
    /// The coordinator this one serves as `sharedSync`, which shows its issues and drives its syncs.
    @ObservationIgnored weak var owningSync: LibrarySync?
    @ObservationIgnored let library: ProjectLibrary
    @ObservationIgnored let lifecycle: ProjectLifecycle
    @ObservationIgnored let secretStore: any SecretStore
    @ObservationIgnored let transport: any SyncTransport
    @ObservationIgnored let directory: URL
    @ObservationIgnored let now: () -> Date
    @ObservationIgnored var store: SyncBaseStore?
    /// Called when sync turns itself off (its iCloud data was deleted or reset), so the setting can follow.
    @ObservationIgnored public var onStop: ((SyncStopReason) -> Void)?
    /// Called once a change made here is queued, so the app can sync soon: sending alone never sends a deletion, which
    /// waits for a fetch (`shouldSend`).
    @ObservationIgnored public var onLocalChange: (() -> Void)?
    /// Called as an account first syncs on this Mac, once `backUp` has copied what's here and before anything is sent
    /// or applied, so the app can say what syncs.
    @ObservationIgnored public var onFirstSync: (() -> Void)?

    /// Each zone's project, folder, request, environment, or Global records as this Mac holds them, built once per change
    /// rather than once per record sent. Current values are built fresh, since scripts change them on every run.
    @ObservationIgnored var encoded: [SyncZone: [SyncRecordID: SyncRecord]] = [:]
    /// Whether Reqling is frontmost. Fetched changes wait until it is, so applying one never shows a Keychain dialog in
    /// the background or writes while no one is looking, and nothing is sent while they wait.
    @ObservationIgnored var isActive = true
    /// What fetches delivered in the background, in order, replayed on coming forward (`applyHeldChanges`), so each
    /// fetch is judged with only its own zones applied before it.
    @ObservationIgnored var heldEvents: [HeldFetchEvent] = []
    /// The zone deletions of the fetch being applied, judged together once it finishes (`finish(wholeDelivery:)`).
    @ObservationIgnored var heldZoneDeletions: [(SyncZone, SyncZoneDeletionReason)] = []
    /// The personal zones the fetch being applied delivered, applied once it finishes, after its project zones.
    @ObservationIgnored var personalAwaitingFetchEnd: [SyncFetchedZone] = []
    /// The server's records that saves conflicted with and that a fetch must place first, with nothing else held up for
    /// them. A quit forgets them, but not the edits, which then conflict again.
    @ObservationIgnored var conflictsAwaitingFetch: [SyncRecordID: SyncRecord] = [:]
    /// What older Macs left that may fill in personal values once those zones are applied, each with the personal
    /// record it stands for (`mergeLegacy`).
    @ObservationIgnored var legacyAwaitingFetchEnd: [(original: SyncRecord, personal: SyncRecord)] = []
    /// The zones the fetch under way has delivered, so a whole one can tell which zones are gone.
    @ObservationIgnored var deliveredZones: Set<SyncZone> = []
    /// Whether a refetch was asked for since the current fetch began, so finishing a whole one keeps the request.
    @ObservationIgnored var refetchRaised = false
    /// Whether a whole fetch left something to fetch again, which another won't fix before a relaunch or Sync Now.
    @ObservationIgnored var wholeFetchFellShort = false
    /// The records out for saving, with the edit time each went out with: a project deleted while one is out may
    /// still be saved by it, so it gets a tombstone (`sendTombstone`).
    @ObservationIgnored var sentEdits: [SyncRecordID: Date] = [:]
    /// When the last fetch finished, which a deletion must postdate before it goes out (`shouldSend`).
    @ObservationIgnored var lastFetchFinished: Date = .distantPast
    /// The transport's state from the latest fetch or send, saved once what it covers is applied.
    @ObservationIgnored var unsavedTransportState: Data?
    /// Requests each project lost and gained in one fetch, so a move between projects carries its history.
    @ObservationIgnored var removedRequests: [ProjectID: Set<RequestNodeID>] = [:]
    @ObservationIgnored var addedRequests: [ProjectID: Set<RequestNodeID>] = [:]
    /// Records whose secrets stay unsent because this Mac lacks a value the server holds (`noteWithheld`).
    @ObservationIgnored var withheld: Set<SyncRecordID> = []
    /// Whether `start` ran with no `stop` or server reset since; nothing reconnects or syncs otherwise.
    @ObservationIgnored var isRunning = false
    /// Counts connections, so one that a stop or another connection replaced while it awaited gives up.
    @ObservationIgnored var connection = 0
    /// Whether reading the account failed, rather than finding none signed in, so coming forward or Sync Now tries again.
    @ObservationIgnored var needsReconnect = false
    /// Records whose sending merely failed, which iCloud drops rather than retrying, to send again on the next sync.
    @ObservationIgnored var failedSends: Set<SyncRecordID> = []
    /// Whether a zone's save or deletion failed, so the zone deletions this Mac still owes go out again.
    @ObservationIgnored var zoneChangeFailed = false
    /// Zones whose save failed for good, so a record refused for want of one waits for Sync Now (`failedSends`)
    /// rather than queuing the zone again, round after round.
    @ObservationIgnored var failingZones: Set<SyncZone> = []
    /// Whether a sync runs, and whether another was asked for meanwhile, which it runs next rather than alongside: two
    /// at once would each fetch over from the start, cancelling the other's.
    @ObservationIgnored var isSyncing = false
    /// Whether the library's list was set aside, for the shared coordinator, which squares its projects with the list
    /// after its owner took the library's word for it (`reconcileListedProjects`).
    @ObservationIgnored var registryWasSetAside = false
    @ObservationIgnored var syncAsked: (retryingFailures: Bool, asked: Bool) = (false, false)

    /// With `sharedTransport`, also syncs the projects other people share with this account through it, in a coordinator
    /// of its own kept under `directory/Shared`.
    init(
        library: ProjectLibrary,
        lifecycle: ProjectLifecycle,
        secretStore: any SecretStore,
        directory: URL,
        transport: any SyncTransport,
        sharedTransport: (any SyncTransport)? = nil,
        role: SyncRole = .own,
        now: @escaping () -> Date = Date.init
    ) {
        self.role = role
        self.library = library
        self.lifecycle = lifecycle
        self.secretStore = secretStore
        self.directory = directory
        self.transport = transport
        self.now = now
        if let sharedTransport {
            let shared = LibrarySync(
                library: library,
                lifecycle: lifecycle,
                secretStore: secretStore,
                directory: directory.appendingPathComponent("Shared", isDirectory: true),
                transport: sharedTransport,
                role: .shared,
                now: now
            )
            shared.owningSync = self
            sharedSync = shared
        }
    }

    var projectsDirectory: URL {
        library.configuration.defaultProjectsDirectory
    }

    /// `SyncBaseStore.State.clockSkew`.
    var clockSkew: TimeInterval {
        store?.state.clockSkew ?? 0
    }

    /// When an edit was made that nothing dated, as to values kept while they couldn't sync: before any other, so what
    /// iCloud holds wins, and only what it lacks goes up.
    static let undated = Date(timeIntervalSince1970: 0)

    /// Asks for everything to be fetched again as soon as a sync can (`syncNow`), for a new reason, as when a project
    /// comes back, which a whole fetch that fell short before mustn't hold up.
    func requestRefetch() {
        refetchAfterFailure()
        wholeFetchFellShort = false
    }

    /// Asks for a refetch because something fetched couldn't be applied; repeated failures wait for Sync Now.
    func refetchAfterFailure() {
        store?.update { $0.needsRefetch = true }
        refetchRaised = true
    }

    /// Changes to `id` that couldn't be taken as they came, as while its files couldn't be read, arrive with a refetch;
    /// not while one deleted on another Mac waits to go from here, which takes none.
    func refetchIfUnread(_ id: ProjectID) {
        guard let store, store.state.unreadProjects.contains(id), !isTombstoned(.project(id)) else {
            return
        }
        store.update { $0.unreadProjects.remove(id) }
        requestRefetch()
    }

    // MARK: - Starting and stopping

    /// Signs in to the transport's account and syncs everything in scope.
    public func start() async {
        isRunning = true
        sharedSync?.isRunning = true
        library.changeObserver = { [weak self] change in
            self?.libraryChanged(change)
        }
        transport.delegate = self
        sharedSync.map { $0.transport.delegate = $0 }
        await connect()
    }

    /// Stops listening, keeping both copies of everything.
    public func stop() {
        halt()
        status = .off
    }

    /// Stops listening to the library and the transport, and ends any connection still awaiting.
    private func halt() {
        isRunning = false
        connection += 1
        if role == .own {
            library.changeObserver = nil
        }
        transport.delegate = nil
        store?.save()
        store = nil
        personalAwaitingFetchEnd = []
        conflictsAwaitingFetch = [:]
        legacyAwaitingFetchEnd = []
        if let sharedSync {
            sharedSync.dropConnection()
            sharedSync.halt()
            sharedSync.status = .off
        }
    }

    /// Opens the signed-in account's state, or pauses when the account isn't the one this Mac last synced with. Accepting
    /// a new account merges into it only the projects in `merging`, and Global with them unless `merging` is empty; the
    /// rest stay on this Mac, out of sync.
    func connect(acceptingNewAccount merging: Set<ProjectID>? = nil) async {
        guard isRunning else {
            return
        }
        connection += 1
        let attempt = connection
        dropConnection()
        let account: String?
        do {
            account = try await transport.accountID()
        } catch {
            if attempt == connection {
                needsReconnect = true
                status = .failed("Reqling couldn't reach iCloud. It tries again when it comes to the front.")
            }
            return
        }
        guard attempt == connection, let store = openStore(for: account, merging: merging) else {
            return
        }
        transport.start(with: store.state.transportState, account: account)
        // Opened first, so this one's resume can tell which listed projects are someone else's (`listedProject`).
        sharedSync?.open(account: account)
        resume(store)
        sharedSync?.resumeOpened()
        // This coordinator syncs it from here (`syncNow`), once its own changes are fetched.
        guard role == .own else {
            return
        }
        if !store.state.awaitingConfirmation.isEmpty {
            status = .confirmingDeletions(store.state.awaitingConfirmation)
            return
        }
        await syncNow()
    }

    /// `account`'s state, opened, or `nil` when there's none to sync: signed out, a key the Keychain won't give, or, for
    /// the own coordinator, an account other than the one this Mac last synced with, until the person chooses what
    /// merges into it (`merging`).
    func openStore(for account: String?, merging: Set<ProjectID>?) -> SyncBaseStore? {
        guard let account else {
            status = .signedOut
            sharedSync?.dropConnection()
            return nil
        }
        guard let key = loadKey() else {
            needsReconnect = true
            status = .failed("Reqling couldn't use its iCloud key in the Keychain. It tries again when it comes to the front.")
            return nil
        }
        let folder = SyncBaseStore.folderName(for: account)
        // The coordinator that owns this one decided already whether this is the account to sync.
        if role == .own, let last = lastAccountFolder(), last != folder, merging == nil {
            status = .accountChanged
            sharedSync?.dropConnection()
            return nil
        }
        if role == .own {
            rememberAccountFolder(folder)
        }
        let store = SyncBaseStore(directory: directory, account: account, key: key)
        self.store = store
        sharedByYou = store.state.ownedShares.compactMapValues(\.audience)
        status = .syncing
        if role == .own, store.isFirstSync {
            // An account the person just chose what to merge into needs no word on what syncs.
            beginFirstSync(in: store, announcing: merging == nil)
        }
        if let merging {
            keepOutOfNewAccount(allBut: merging)
        }
        return store
    }

    /// Forgets the connection in use, so nothing of a previous account's applies to the next, even should it fail, and
    /// nothing syncs until one is made.
    func dropConnection() {
        store?.save()
        store = nil
        transport.stop()
        heldEvents = []
        heldZoneDeletions = []
        personalAwaitingFetchEnd = []
        conflictsAwaitingFetch = [:]
        legacyAwaitingFetchEnd = []
        deliveredZones = []
        refetchRaised = false
        wholeFetchFellShort = false
        sentEdits = [:]
        unsavedTransportState = nil
        lastFetchFinished = .distantPast
        withheld = []
        needsReconnect = false
        failedSends = []
        zoneChangeFailed = false
        failingZones = []
    }

    /// Picks up where `store` left off: what a newer version wrote is judged again once this one is newer than when it
    /// was held back, deletions made here outlive the queue they were in, and everything changed meanwhile is queued.
    func resume(_ store: SyncBaseStore) {
        let isDeferring = !store.state.deferred.isEmpty || store.state.libraryDeferred
        if isDeferring, store.state.deferredAt != SyncBaseStore.versions {
            liftDeferrals(in: store)
            requestRefetch()
        }
        transport.enqueue(store.state.outgoingTombstones.map { .save(LibraryRecordCoder.tombstoneRecordID($0)) })
        // Each personal zone first; its project's follows once that's gone (`handleSent`).
        transport.enqueue(store.state.outgoingZoneDeletions.map { .deleteZone(.personal($0)) })
        // Leaving a share outlives a quit, as a deletion does.
        transport.enqueue(store.state.leaving.sorted().map { .delete(SyncRecordID.share(in: .project($0))) })
        // A tombstone withdrawn as its project came back (`readd`) has no record here to reconcile, so its deletion,
        // kept pending, is queued again; left on the server, it would stop other Macs sending the project's edits.
        let tombstones = SyncZone.library.name + "/" + SyncRecordID.tombstonePrefix
        transport.enqueue(store.state.pending.filter { $0.value.isDeletion && $0.key.hasPrefix(tombstones) }
            .compactMap { ProjectID(string: String($0.key.dropFirst(tombstones.count))) }
            .sorted()
            .map { .delete(LibraryRecordCoder.tombstoneRecordID($0)) })
        forgetSetAsideScopes()
        reconcileListedProjects()
        reconcileEverything(stampingFromFiles: true)
    }

    /// Fetches what changed, then sends what's queued, including anything the fetch merged. Fetching first matters for
    /// deletions, which the server applies whatever version it holds: an edit another Mac made to a record deleted here
    /// arrives, and beats the deletion, before the deletion goes out. In the background it only fetches, since what it
    /// fetched waits for Reqling to come forward.
    ///
    /// What couldn't be applied (`State.needsRefetch`) is fetched whole first, and once more in front should this fetch
    /// leave something, such as a project only part of whose records arrived. A whole fetch that still falls short isn't
    /// repeated on every activation: `retryingFailures`, as Sync Now does, or a relaunch tries again.
    ///
    /// One asked for while another runs runs right after it, once however often it was asked for.
    public func syncNow(retryingFailures: Bool = false) async {
        guard !isSyncing else {
            syncAsked = (syncAsked.retryingFailures || retryingFailures, true)
            return
        }
        isSyncing = true
        defer { isSyncing = false }
        var retrying = retryingFailures
        repeat {
            syncAsked = (false, false)
            await syncOnce(retryingFailures: retrying)
            // Projects shared with this account sync after its own, once the account is known to be the one to sync.
            if let sharedSync, store != nil, canSync {
                await sharedSync.syncNow(retryingFailures: retrying)
            }
            retrying = syncAsked.retryingFailures
        } while syncAsked.asked
    }

    private func syncOnce(retryingFailures: Bool) async {
        guard let store else {
            // Signing in while Reqling was open may have gone unnoticed, so this looks again.
            if needsReconnect || status == .signedOut {
                await connect()
            }
            return
        }
        guard canSync else {
            return
        }
        if retryingFailures {
            wholeFetchFellShort = false
        }
        let attempt = connection
        status = .syncing
        guard await fetch(into: store, attempt: attempt) else {
            return
        }
        if isActive {
            if retryingFailures {
                resendFailures()
            }
            await transport.sendChanges()
            guard attempt == connection else {
                return
            }
            await sendShareTitles()
        }
        store.save()
        if case .syncing = status {
            if isActive, store.state.needsRefetch {
                reportFailure("Some changes from iCloud couldn't be applied yet. Sync Now tries again.")
            } else {
                status = .upToDate(now())
            }
        }
    }

    /// Fetches, refetching whole first when asked, and once more in front should this fetch ask again. `false` when a
    /// stop or another connection replaced `attempt` meanwhile.
    private func fetch(into store: SyncBaseStore, attempt: Int) async -> Bool {
        for _ in 0..<2 {
            // Only in front: in the background a whole fetch's end waits to be applied, so each sync there would start
            // another, every change made meanwhile fetching the whole account again.
            let refetching = isActive && store.state.needsRefetch && !wholeFetchFellShort
            if refetching {
                transport.resetState()
            }
            refetchRaised = false
            await transport.fetchChanges()
            guard attempt == connection else {
                return false
            }
            // A refetch that didn't settle what it was for, whether it asked for another or wasn't whole, as when the
            // engine folded it into one of its own, waits for Sync Now rather than repeating on every sync.
            if refetching, refetchRaised || store.state.needsRefetch {
                wholeFetchFellShort = true
            }
            guard isActive, store.state.needsRefetch, !wholeFetchFellShort else {
                break
            }
        }
        return true
    }

    /// Adds `issue` for Settings once, however often it recurs; the shared coordinator's show with its owner's.
    func report(_ issue: String) {
        if let owningSync {
            owningSync.report(issue)
        } else if !issues.contains(issue) {
            issues.append(issue)
        }
    }

    /// Writes what sync keeps on this Mac; Reqling calls it as it quits.
    public func flush() {
        store?.save()
        sharedSync?.flush()
    }

    var canSync: Bool {
        switch status {
        case .accountChanged, .confirmingDeletions, .stopped, .unavailable, .signedOut:
            false
        case .off, .syncing, .upToDate, .failed:
            true
        }
    }

    /// Reqling came to the front or left it. Coming forward applies what was fetched meanwhile and syncs, since macOS
    /// delivers CloudKit's changes lazily to an app in the background.
    public func setActive(_ active: Bool) async {
        isActive = active
        sharedSync?.isActive = active
        guard active, isRunning else {
            return
        }
        if store != nil {
            applyHeldChanges()
        }
        if let sharedSync, sharedSync.store != nil {
            sharedSync.applyHeldChanges()
        }
        await syncNow()
    }

    /// Turns sync off after the account's data for Reqling was deleted or reset: the SDK requires dropping what was
    /// cached and never sending it back on its own. Project folders are the person's files, so they stay.
    func stopAfterServerReset(_ reason: SyncStopReason) {
        // The transport isn't reset here, which would hand what's queued to a new engine for it to send; stopping ends
        // the engine, queue and all, and turning sync on again starts from no state.
        store?.reset()
        store = nil
        halt()
        status = .stopped(reason)
        onStop?(reason)
    }
}

/// One thing a fetch delivered while Reqling was in the background.
enum HeldFetchEvent {
    case zone(SyncFetchedZone)
    case zoneDeletion(SyncZone, SyncZoneDeletionReason)
    /// A fetch finished, when it did, with the zones it delivered when it was whole.
    case finish(wholeDelivery: Set<SyncZone>?, finishedAt: Date)
    /// What a send that was out reported, in its place among the rest: applied before the fetch it followed is judged,
    /// it would make a zone saved meanwhile read as one that fetch should have delivered.
    case sent([SyncSendResult])
}
