import Foundation

/// Zones that vanished from the server, judged once a fetch has delivered everything, so tombstones are known first.
extension LibrarySync {
    func zoneDeleted(_ zone: SyncZone, reason: SyncZoneDeletionReason) {
        if isActive {
            heldZoneDeletions.append((zone, reason))
        } else {
            heldEvents.append(.zoneDeletion(zone, reason))
        }
    }

    /// A fetch finished. In the background its judging waits in line behind its zones, with, for a whole fetch, the
    /// zones it delivered: a later fetch's zones say nothing of what this one left out.
    func finishFetching(wasWhole: Bool) {
        let delivered = wasWhole ? deliveredZones : nil
        deliveredZones = []
        guard isActive else {
            heldEvents.append(.finish(wholeDelivery: delivered, finishedAt: now()))
            return
        }
        finish(wholeDelivery: delivered, fetchedAt: now())
    }

    /// Judges what the fetches applied deleted. `wholeDelivery`, the zones a whole fetch delivered, reports no zone
    /// deletions (`transportDidFinishFetching(wasWhole:)`), so each project zone synced here outside it is judged as
    /// deleted, and none delivered at all means the account's data is gone; and a refetch asked for is done, unless this
    /// one left something again. `fetchedAt` is when the fetch finished, which a deletion queued since must wait out.
    func finish(wholeDelivery: Set<SyncZone>?, fetchedAt: Date) {
        guard let store else {
            return
        }
        if let wholeDelivery {
            noteOwnZones(among: wholeDelivery)
        }
        mergeConflictsAwaitingFetch(in: store, wasWhole: wholeDelivery != nil)
        applyPersonalAwaitingFetchEnd()
        fillLegacyAwaitingFetchEnd()
        lastFetchFinished = fetchedAt
        var deletions = deletionsToJudge(wholeDelivery: wholeDelivery)
        var candidates: [ProjectID] = []
        if role == .shared {
            // However a shared zone went, this account can't reach it: its share ended, or the project did.
            for case (.project(let id), _) in deletions {
                lostAccess(id)
            }
            deletions = []
        }
        for (zone, reason) in deletions {
            switch reason {
            case .purged:
                stopAfterServerReset(.dataDeleted)
                return
            case .encryptedDataReset:
                stopAfterServerReset(.encryptionReset)
                return
            case .deleted:
                if let id = judgeDeletion(of: zone), !candidates.contains(id) {
                    candidates.append(id)
                }
            }
        }
        deletions.forEach { resendValuesIfShared($0.0) }
        let awaiting = store.state.awaitingConfirmation
        let asking = awaiting + candidates.filter { !awaiting.contains($0) }
        if asking.count > 1 {
            store.update { $0.awaitingConfirmation = asking }
            status = .confirmingDeletions(asking)
        } else {
            candidates.forEach(deleteRemotelyDeleted)
        }
        moveOrForgetHistory()
        if let state = unsavedTransportState {
            store.update { $0.transportState = state }
            unsavedTransportState = nil
        }
        store.save()
    }

    /// Takes the projects among a whole fetch's zones as all this person's database holds of their own. Someone else's
    /// here whose values waited on one with its ID (`holdsOwn`) no longer do, and take what the fetch brought for them, so
    /// this comes before its personal zones are applied.
    private func noteOwnZones(among delivered: Set<SyncZone>) {
        guard role == .own, let store else {
            return
        }
        let waiting = library.projects.filter { $0.sharing != nil && holdsOwn($0.id) }.map(\.id)
        store.update { state in
            state.ownZones = Set(delivered.compactMap { if case .project(let id) = $0 { id } else { nil } })
        }
        for id in waiting where !holdsOwn(id) {
            store.update { $0.unreadProjects.remove(id) }
            resendValuesIfShared(.project(id))
        }
    }

    /// The zone deletions this fetch judges now: those it reported, but a deletion while a refetch is asked for, which
    /// waits for it, since the tombstone saying a zone went on purpose may be among what this fetch dropped (a reset of
    /// the account's data can't wait); and, for a whole fetch, the zones it no longer delivers, though none it did.
    private func deletionsToJudge(wholeDelivery: Set<SyncZone>?) -> [(SyncZone, SyncZoneDeletionReason)] {
        var deletions = heldZoneDeletions
        heldZoneDeletions = []
        if refetchRaised, wholeDelivery == nil {
            heldZoneDeletions = deletions.filter { $0.1 == .deleted }
            deletions = deletions.filter { $0.1 != .deleted }
        }
        if let wholeDelivery {
            deletions = deletions.filter { !wholeDelivery.contains($0.0) || $0.1 != .deleted }
            deletions += finishWholeFetch(delivering: wholeDelivery, judging: Set(deletions.map(\.0)))
        }
        return deletions
    }

    /// The project zones synced here that a whole fetch didn't deliver, and weren't already reported deleted, as deleted;
    /// with nothing delivered at all, the account's data as deleted, as only a reset leaves no Global or tombstone; and
    /// the refetch done, unless this fetch asked for another. Global's zone is never judged gone this way.
    private func finishWholeFetch(
        delivering delivered: Set<SyncZone>,
        judging judged: Set<SyncZone>
    ) -> [(SyncZone, SyncZoneDeletionReason)] {
        guard let store else {
            return []
        }
        let synced = store.syncedZones
        // In the shared database, nothing delivered means nothing is shared with this account anymore, not a reset.
        if role == .own, delivered.isEmpty, !synced.isEmpty {
            return [(.library, .purged)]
        }
        if refetchRaised {
            wholeFetchFellShort = true
        } else {
            store.update { $0.needsRefetch = false }
            // `fetch(into:attempt:)` sets it for one whose end waits in the background, too.
            wholeFetchFellShort = false
        }
        // One that's gone holds nothing a deletion could erase.
        store.update { $0.skippedZones.formIntersection(delivered.map(\.name)) }
        // Deleted here and gone already, as by another Mac, though its bases went as this one deleted it.
        let deletedHere = store.state.outgoingZoneDeletions.union(store.state.outgoingTombstones)
        let missing = synced.union(deletedHere.map(SyncZone.project)).subtracting(delivered).subtracting(judged).filter { $0 != .library }
        guard role == .own else {
            // No word on why, so nothing goes to the Trash on it (`lostTrackOf`).
            for case .project(let id) in missing {
                lostTrackOf(id)
            }
            // One that never arrived here, as beside a project of this person's own with its ID, ended unseen.
            store.update { state in
                state.shares = state.shares.filter { id, _ in
                    delivered.contains(.project(id)) || state.leaving.contains(id) || library.project(id)?.sharing != nil
                }
            }
            return []
        }
        return missing.map { ($0, .deleted) }
    }

    /// The project whose zone another Mac deleted on purpose, to move to the Trash here; `nil` when there's none, after
    /// keeping whatever this Mac has.
    private func judgeDeletion(of zone: SyncZone) -> ProjectID? {
        guard let store else {
            return nil
        }
        guard case .project(let id) = zone else {
            // Global's zone goes only with a reset; this Mac's copy goes up again. A personal one's edits may be newer than its
            // deletion, as for a shared project with a deleted one's ID.
            store.forget(zone, keepingEdits: true)
            return nil
        }
        store.update { $0.ownZones?.remove(id) }
        if store.state.outgoingZoneDeletions.contains(id) || store.state.outgoingTombstones.contains(id) {
            // Deleted here already.
            store.forget(zone)
            store.update { state in
                state.outgoingZoneDeletions.remove(id)
                if state.tombstones.contains(id) {
                    // Another Mac's tombstone stands for this one's, which would never go out as a change.
                    state.outgoingTombstones.remove(id)
                }
            }
            // The Mac that deleted it deleted its personal zone first: what's there now came since.
            transport.cancelPending(in: .personal(id))
            return nil
        }
        guard store.hasBases(in: zone), let project = library.project(id), project.sharing == nil, !store.state.detached.contains(id) else {
            // Nothing here that syncs: a project this Mac never had, one removed from it, someone else's with its ID, or
            // one already detached.
            store.forget(zone)
            return nil
        }
        if store.state.tombstones.contains(id), isInScope(project) {
            return id
        }
        // Gone without anyone deleting it: keep this Mac's copy, and stop syncing it.
        store.forget(zone)
        store.update { $0.detached.insert(id) }
        report("\(name(of: zone)) disappeared from iCloud, so it stays on this Mac and no longer syncs.")
        return nil
    }

    /// A project that can't go to the Trash stays here, detached, rather than being uploaded again as new.
    func deleteRemotelyDeleted(_ id: ProjectID) {
        // Its personal zone goes too where a Mac before `personal` left it, but not when values came for it that this Mac
        // didn't take: they may be for someone else's project with its ID, given on the Mac that deleted this one.
        let leavesPersonalZone = store.map { $0.hasBases(in: .personal(id)) && !$0.state.unreadProjects.contains(id) } ?? false
        for zone in [SyncZone.project(id), .personal(id)] {
            store?.forget(zone)
            transport.cancelPending(in: zone)
        }
        encoded[.project(id)] = nil
        do {
            try lifecycle.deleteSyncedProject(id)
            if leavesPersonalZone {
                transport.enqueue([.deleteZone(.personal(id))])
            }
            sharedSync?.refetchIfShared(id)
        } catch {
            store?.update { $0.detached.insert(id) }
            report("\(name(of: .project(id))) was deleted on another Mac but couldn't be moved to the Trash here, so it stays and no longer syncs.")
        }
    }

    /// A request that left one project and arrived in another in one fetch was moved, so its history goes with it.
    private func moveOrForgetHistory() {
        for (project, requests) in removedRequests {
            for request in requests {
                if let destination = addedRequests.first(where: { $0.value.contains(request) })?.key, library.project(destination) != nil {
                    lifecycle.runner.moveHistory(of: [request], from: project, to: destination)
                } else {
                    lifecycle.runner.forget(request, in: project)
                }
            }
        }
        removedRequests = [:]
        addedRequests = [:]
    }
}

extension LibrarySync: SyncTransportDelegate {
    func record(for id: SyncRecordID) -> SyncRecord? {
        outgoingRecord(for: id)
    }

    /// Nothing goes out in the background, while fetched changes wait, or while sync is paused. A deletion also waits for
    /// a fetch made since it and within `deletionFetchWindow`, which brings any edit another Mac made meanwhile to beat
    /// it, since the server deletes whatever version it holds, and for an edit fetched but not taken (`noteSkipped`); and
    /// nothing recreates a project another Mac deleted.
    func shouldSend(_ change: SyncPendingChange) -> Bool {
        guard let store, isActive, canSync, !isHoldingFetchedChanges else {
            return false
        }
        switch change {
        case .saveZone, .deleteZone:
            // Another person's zone: only its owner makes or deletes it.
            guard role == .own else {
                return false
            }
        case .save, .delete:
            break
        }
        switch change {
        case .saveZone(let zone):
            return !isTombstoned(zone)
        case .save(let id):
            return !isTombstoned(id.zone) && !isHeldBackFromSending(id)
        case .delete(let id):
            if let pending = store.pending(id), pending.isDeletion,
               pending.editedAt > lastFetchFinished || now().timeIntervalSince(lastFetchFinished) > Self.deletionFetchWindow {
                return false
            }
            let mayBeatIt = store.state.skippedZones.contains(id.zone.name) && LibraryRecordCoder.tombstonedProject(id) == nil
            return !mayBeatIt && !isHeldBackFromSending(id) && !mayLackFiles(id.zone)
        case .deleteZone:
            return true
        }
    }

    static let deletionFetchWindow: TimeInterval = 60

    /// Whether `zone` belongs to a project another Mac deleted, and not to someone else's with that project's ID.
    func isTombstoned(_ zone: SyncZone) -> Bool {
        guard let id = zone.project, let store else {
            return false
        }
        return store.state.tombstones.contains(id) && library.project(id)?.sharing == nil
    }

    /// Whether the project whose zone this is may lack files here that it had, so what reads as deleted there, or as blank
    /// for a script, may only be missing: a reconcile finds what really changed once it's read whole again.
    func mayLackFiles(_ zone: SyncZone) -> Bool {
        guard let id = zone.project, let local = library.project(id) else {
            return false
        }
        return local.document == nil || !isReadFully(local)
    }

    /// Whether `id` belongs to something held back from syncing since it was queued. Tombstones always go.
    private func isHeldBackFromSending(_ id: SyncRecordID) -> Bool {
        guard let store else {
            return true
        }
        switch id.zone {
        case .project(let project), .personal(let project):
            return store.state.deferred.contains(project) || store.state.detached.contains(project)
        case .library:
            return LibraryRecordCoder.tombstonedProject(id) == nil && (store.state.libraryDeferred || store.state.libraryDetached)
        }
    }

    func transport(didFetch zone: SyncFetchedZone) {
        deliveredZones.insert(zone.zone)
        apply(zone)
    }

    func transport(didDeleteZone zone: SyncZone, reason: SyncZoneDeletionReason) {
        zoneDeleted(zone, reason: reason)
    }

    func transportDidFinishFetching(wasWhole: Bool) {
        finishFetching(wasWhole: wasWhole)
    }

    /// Results that arrive while fetched changes wait in the background wait with them, in order (`HeldFetchEvent.sent`).
    func transport(didSend results: [SyncSendResult]) {
        guard heldEvents.isEmpty else {
            heldEvents.append(.sent(results))
            return
        }
        handleSent(results)
        store?.save()
    }

    /// Kept at once when nothing fetched waits to be applied, so what was sent isn't sent again after a quit; otherwise
    /// once the waiting changes are applied (`finishFetching`).
    func transport(didUpdateState state: Data) {
        guard let store else {
            return
        }
        if isHoldingFetchedChanges {
            unsavedTransportState = state
        } else {
            store.update { $0.transportState = state }
            unsavedTransportState = nil
        }
    }

    /// Changes dropped undelivered are fetched again whole (`syncNow`); a fetch that merely failed says so in Settings.
    func transportFetchFailed(_ message: String, lostChanges: Bool) {
        if lostChanges {
            refetchAfterFailure()
        } else {
            reportFailure(message)
        }
    }

    func transportAccountDidChange() {
        // The account is one for both databases, and the coordinator that owns this one reconnects both.
        if let owningSync {
            owningSync.transportAccountDidChange()
            return
        }
        Task { await connect() }
    }
}
