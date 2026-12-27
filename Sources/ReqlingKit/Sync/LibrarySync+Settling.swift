import Foundation

/// Taking what a fetch brought, once it's written here, as agreed with the server.
extension LibrarySync {
    /// What a fetch merged into a project here: the records to write, from the ones it changed and deleted.
    struct MergedProject {
        let records: [SyncRecordID: SyncRecord]
        let changed: [SyncRecord]
        let deleted: [SyncRecordID]
        let outcome: MergeOutcome
    }

    /// `changed` as it's taken as agreed now. What waits to fill in (`fillLegacyAwaitingFetchEnd`) is taken only once
    /// written there: an environment's own fields now, its secret values then, and current values whole then.
    func settling(_ changed: [SyncRecord]) -> [SyncRecord] {
        let waiting = Set(legacyAwaitingFetchEnd.map(\.original.id))
        return changed.compactMap { record in
            guard waiting.contains(record.id) else {
                return record
            }
            guard record.type == .environment else {
                return nil
            }
            var fieldsOnly = record
            fieldsOnly.secrets = nil
            return fieldsOnly
        }
    }

    /// Records what was written as agreed with the server. A merge with nothing left to send holds this Mac's edit, if
    /// any, so its pending entry goes; so does one for a record deleted on both sides.
    func settle(_ changed: [SyncRecord], deleted: [SyncRecordID], outcome: MergeOutcome) {
        guard let store else {
            return
        }
        for record in changed {
            store.setBase(from: record)
            if !outcome.resend.contains(.save(record.id)) {
                store.clearPending(record.id)
            }
        }
        for recordID in deleted {
            store.removeBase(recordID)
            if !outcome.kept.contains(recordID) {
                store.clearPending(recordID)
            }
        }
    }

    /// Settles what a save of `id` that failed part way had written, which would otherwise pass for this Mac's own edits
    /// once the Mac that made them takes them back, and queues what of it goes back out: an edit that beat a deletion here
    /// replaces it, or the deletion would still be sent. This person's values, not brought over yet, wait for the next fetch.
    func settleWritten(_ merged: MergedProject, in id: ProjectID) {
        let zone = SyncZone.project(id)
        // A file the failed save found unreadable would pass for a deletion that landed.
        guard store?.hasBases(in: zone) == true, library.project(id).map(isReadFully) == true, let held = localRecords(in: zone) else {
            return
        }
        let written = merged.changed.compactMap { record -> SyncRecord? in
            guard let copy = held[record.id], role == .shared || !isLegacyPersonalData(record), let landed = merged.records[record.id] else {
                return nil
            }
            guard copy.payload != landed.payload else {
                return record
            }
            // Its fields can have landed without all it lists. Agreed on listing only what's here, so the rest arrives as new.
            let isHeld = { (name: String) in held[SyncRecordID(zone: zone, name: name)] != nil }
            guard copy.payload == ProjectRecordCoder.payload(of: landed, listing: isHeld) else {
                return nil
            }
            var agreed = record
            agreed.payload = ProjectRecordCoder.payload(of: record, listing: isHeld)
            return agreed
        }
        settle(settling(written), deleted: merged.deleted.filter { held[$0] == nil }, outcome: merged.outcome)
        queue(written.map { .save($0.id) }.filter(merged.outcome.resend.contains), from: held)
    }
}
