import Foundation

/// This Mac's queued changes as they go out, and what the server said about each.
extension LibrarySync {
    /// The record to send for `id`, or `nil` to drop the change: one in a project whose copy here can't be trusted
    /// (`mayLackFiles`), or whose ID now lists someone else's, or this person's own in its place; or one holding only what
    /// the server has, as a save queued before a merge settled it, which would otherwise go out as a newer edit. Its
    /// `editedAt` reads on the server's clock (`clockSkew`).
    func outgoingRecord(for id: SyncRecordID) -> SyncRecord? {
        guard let store, !mayLackFiles(id.zone), isOfListedProject(id.zone) else {
            return nil
        }
        var record: SyncRecord
        if let project = LibraryRecordCoder.tombstonedProject(id) {
            guard store.state.outgoingTombstones.contains(project), let tombstone = try? LibraryRecordCoder.tombstoneRecord(project) else {
                return nil
            }
            record = tombstone
        } else if id.name.hasPrefix(SyncRecordID.currentValuesPrefix) {
            guard let values = currentValuesRecords(in: id.zone)[id] else {
                return nil
            }
            record = sendable(values)
        } else {
            guard let local = localRecords(in: id.zone)?[id] else {
                return nil
            }
            record = sendable(local)
        }
        let base = store.base(id)
        // Saved without its secrets, the ones someone else left there would go on under this account's name, and its
        // Macs would take them. Its edit waits for the project's header to save (`advanceBringingOver`), which clears it.
        if role == .own, record.type == .environment, record.secrets == nil, base?.isOthers == true {
            return nil
        }
        if store.pending(id) == nil, !differs(record, from: base) {
            return nil
        }
        let edited = store.pendingEdit(id) ?? now()
        sentEdits[id] = edited
        record.editedAt = edited.addingTimeInterval(-clockSkew)
        record.systemFields = base?.systemFields
        return record
    }

    private func isOfListedProject(_ zone: SyncZone) -> Bool {
        guard let id = zone.project, let local = library.project(id) else {
            return true
        }
        return if case .personal = zone { syncsValues(of: local) } else { syncsProjectZone(local) }
    }

    func handleSent(_ results: [SyncSendResult]) {
        guard let store else {
            return
        }
        var conflicts: [SyncZone: [SyncRecord]] = [:]
        for result in results {
            noteOutcome(of: result)
            switch result {
            case .saved(let record):
                saved(record)
            case .deleted(let id):
                deleted(id, in: store)
            case .zoneSaved(let zone):
                failingZones.remove(zone)
            case .zoneSaveFailed(let zone, let message):
                reportFailure(message)
                failingZones.insert(zone)
            case .zoneDeleted(let zone):
                zoneDeleted(zone, in: store)
            case .conflict(let id, let server):
                // The server already holds a tombstone for it: as good as saved.
                guard LibraryRecordCoder.tombstonedProject(id) == nil else {
                    tombstoneSaved(id)
                    store.setBase(from: server)
                    continue
                }
                guard !awaitsFetch(id.zone) else {
                    conflictsAwaitingFetch[id] = server
                    syncAgain()
                    continue
                }
                conflicts[id.zone, default: []].append(server)
            case .zoneMissing(let id):
                zoneMissing(for: id, in: store)
            case .missingOnServer(let id):
                store.update { $0.bases[id.description]?.systemFields = nil }
                transport.enqueue([.save(id)])
            case .tooLarge(let id):
                refusedAsTooLarge(id)
            case .permissionDenied(let id):
                permissionDenied(id)
            case .failed(let id, let message):
                reportFailure(message)
                if id == nil {
                    zoneChangeFailed = true
                }
            }
        }
        merge(conflicts, in: store)
        if role == .own {
            advanceBringingOver(after: results)
        }
    }

    /// Each zone's conflicts merge and write once, not once per record. An edit here that the merge didn't settle, as
    /// when the server's record was what this Mac last synced, goes out again on the server's version; but only once
    /// the merge took, since one that couldn't be written would conflict the same way again.
    private func merge(_ conflicts: [SyncZone: [SyncRecord]], in store: SyncBaseStore) {
        for (zone, records) in conflicts {
            apply(SyncFetchedZone(zone: zone, changed: records, deleted: []), deferringPersonal: false)
            resendUnsettled(records, in: store)
        }
    }

    private func resendUnsettled(_ records: [SyncRecord], in store: SyncBaseStore) {
        let settled = records.filter { store.base($0.id)?.systemFields == $0.systemFields }
        transport.enqueue(settled.filter { store.pending($0.id).map { !$0.isDeletion } == true }.map { .save($0.id) })
    }

    /// Whether a conflict in `zone` waits for the next fetch, as one over a value for someone else's project does: it may
    /// be with one of this person's own with its ID, which only a fetch tells (`holdsOwn`).
    private func awaitsFetch(_ zone: SyncZone) -> Bool {
        guard case .personal(let project) = zone else {
            return false
        }
        return library.project(project)?.sharing != nil
    }

    /// Merges the conflicts that waited for the fetch ending, before the newer values it may have brought for them. While
    /// a whole fetch is due, they wait for that one, since `canApplyPersonal` would refuse them.
    func mergeConflictsAwaitingFetch(in store: SyncBaseStore, wasWhole: Bool) {
        guard wasWhole || !store.state.needsRefetch else {
            return
        }
        let waiting = conflictsAwaitingFetch
        conflictsAwaitingFetch = [:]
        for (zone, records) in Dictionary(grouping: waiting.values, by: \.id.zone) {
            if case .personal(let project) = zone {
                applyPersonal(project, SyncFetchedZone(zone: zone, changed: records, deleted: [], isWhole: wasWhole))
                resendUnsettled(records, in: store)
            }
        }
    }

    /// A zone this Mac deleted is gone. A deleted project's personal zone goes first, so none of its values outlive it
    /// should Reqling quit between, and the project's own follows.
    private func zoneDeleted(_ zone: SyncZone, in store: SyncBaseStore) {
        store.forget(zone)
        switch zone {
        case .personal(let project) where store.state.outgoingZoneDeletions.contains(project):
            transport.enqueue([.deleteZone(.project(project))])
        case .project(let project):
            store.update { state in
                state.outgoingZoneDeletions.remove(project)
                state.ownZones?.remove(project)
            }
            resendValuesIfShared(zone)
        case .personal, .library:
            break
        }
    }

    /// A record this Mac deleted is gone. Its project's share going means this account left it, so the zone's deletion
    /// that follows finds nothing left to do (`lostAccess`).
    private func deleted(_ id: SyncRecordID, in store: SyncBaseStore) {
        store.removeBase(id)
        store.clearPending(id)
        if id.name == SyncRecordID.shareName, case .project(let project) = id.zone {
            store.update { state in
                state.shares[project] = nil
                state.leaving.remove(project)
            }
        }
    }

    /// Forgets the edit time sent with a record that wasn't saved, and keeps one that failed to send for the next sync.
    private func noteOutcome(of result: SyncSendResult) {
        guard let id = result.recordID else {
            return
        }
        switch result {
        case .saved:
            failedSends.remove(id)
        case .failed:
            sentEdits[id] = nil
            failedSends.insert(id)
        default:
            sentEdits[id] = nil
            failedSends.remove(id)
        }
    }

    /// Queues again what merely failed to send, as a deletion when that's what this Mac has pending: iCloud drops such a
    /// change rather than retrying it, as for a full quota. Only Sync Now does, and a relaunch rebuilds the rest, so a
    /// change that keeps failing isn't sent again after every edit.
    func resendFailures() {
        guard let store else {
            return
        }
        transport.enqueue(failedSends.sorted { $0.description < $1.description }.map { id in
            store.pending(id)?.isDeletion == true ? .delete(id) : .save(id)
        })
        failedSends = []
        failingZones = []
        if zoneChangeFailed {
            zoneChangeFailed = false
            transport.enqueue(store.state.outgoingTombstones.map { .save(LibraryRecordCoder.tombstoneRecordID($0)) })
            transport.enqueue(store.state.outgoingZoneDeletions.map { .deleteZone(.personal($0)) })
        }
    }

    /// Takes `record` as agreed, measuring the clock skew from it, and its edit as sent unless this Mac's copy differs
    /// from it still.
    private func saved(_ record: SyncRecord) {
        guard let store else {
            return
        }
        sentEdits[record.id] = nil
        // One reported after a fetch that had settled it, or it would put the older value back.
        conflictsAwaitingFetch[record.id] = nil
        if let server = record.serverModifiedAt {
            store.update { $0.clockSkew = self.now().timeIntervalSince(server) }
        }
        if let project = record.id.zone.project,
           store.state.outgoingTombstones.contains(project) || store.state.outgoingZoneDeletions.contains(project) {
            // Saved as the project was deleted here: its zones go, so nothing of it is kept.
            return
        }
        tombstoneSaved(record.id)
        store.setBase(from: record, isSaved: true)
        guard let pending = store.pending(record.id), !pending.isDeletion else {
            return
        }
        // Judged by content, not by edit times, which two quick edits can share. A copy here that still differs was
        // edited while this save was out, and iCloud drops a save queued meanwhile with the one it took, so it goes again.
        let isValues = record.id.name.hasPrefix(SyncRecordID.currentValuesPrefix)
        let held = isValues ? currentValuesRecords(in: record.id.zone)[record.id] : localRecords(in: record.id.zone)?[record.id]
        if let held, differs(sendable(held), from: store.base(record.id)) {
            transport.enqueue([.save(record.id)])
        } else {
            store.clearPending(record.id)
        }
    }

    /// Notes what iCloud refused as too large, so the same content isn't sent again.
    private func refusedAsTooLarge(_ id: SyncRecordID) {
        guard let store else {
            return
        }
        if let record = outgoingRecord(for: id) {
            store.update { $0.tooLarge[id.description] = self.contentFingerprint(record) }
        }
        sentEdits[id] = nil
        // Its pending entry stays: the edit is still this Mac's alone, and must beat a deletion from another Mac.
        report("An item in \(name(of: id.zone)) is too large for iCloud, so it stays on this Mac.")
    }

    /// A saved tombstone lets its zone be deleted, and that deletion is kept in the state until it's done.
    private func tombstoneSaved(_ id: SyncRecordID) {
        guard let store, let project = LibraryRecordCoder.tombstonedProject(id), store.state.outgoingTombstones.contains(project) else {
            return
        }
        store.update { state in
            state.outgoingTombstones.remove(project)
            state.outgoingZoneDeletions.insert(project)
        }
        // Its personal zone first; the project's follows once that's gone (`handleSent`).
        transport.enqueue([.deleteZone(.personal(project))])
    }

    /// A save refused because its zone is gone. Sent before its zone was, as in a first upload, it goes again with the
    /// zone; a zone that failed to save holds it until Sync Now (`failingZones`). Otherwise the zone existed and is gone,
    /// which only the next fetch can explain: deleted with a tombstone, or vanished, and either way judged there
    /// (`judgeDeletion(of:)`), never recreated here.
    private func zoneMissing(for id: SyncRecordID, in store: SyncBaseStore) {
        if role == .shared {
            // Another person's zone, which only its owner makes: gone, as the next fetch says (`lostAccess`).
            requestRefetch()
        } else if let project = id.zone.project, store.state.tombstones.contains(project) {
            // Deleted on another Mac; the fetch that brought the tombstone deletes it here.
            store.clearPending(id)
        } else if failingZones.contains(id.zone) {
            failedSends.insert(id)
        } else if !store.hasBases(in: id.zone), isStillSyncing(id.zone) {
            transport.enqueue([.saveZone(id.zone), .save(id)])
        }
    }

    /// Whether `zone` is still one to sync into: Global's, or a project's that's here and syncs.
    private func isStillSyncing(_ zone: SyncZone) -> Bool {
        guard let project = zone.project else {
            return true
        }
        return library.project(project).map(isSyncable) ?? false
    }

    /// Shows a failure in Settings, unless sync is paused for a choice that saying so would hide.
    func reportFailure(_ message: String) {
        // The shared coordinator's show in Settings as its owner's.
        owningSync?.reportFailure(message)
        switch status {
        case .accountChanged, .confirmingDeletions, .stopped, .off, .unavailable, .signedOut:
            break
        case .syncing, .upToDate, .failed:
            status = .failed(message)
        }
    }

    func name(of zone: SyncZone) -> String {
        switch zone {
        case .library: "Global"
        case .project(let id), .personal(let id): library.project(id).map { "“\($0.name)”" } ?? "a project"
        }
    }
}
