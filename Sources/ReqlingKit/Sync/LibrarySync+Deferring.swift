import Foundation

/// Holding back what this version can't read, rather than leaving gaps that would read as deletions.
extension LibrarySync {
    /// Holds `id` back: `untilUpdate` for records from a newer version, which an update fetches again; otherwise, as for
    /// a record that wouldn't decode, until the next launch (`SyncBaseStore.State.deferredAt`).
    func deferProject(_ id: ProjectID, untilUpdate: Bool) {
        store?.update { state in
            Self.noteDeferral(untilUpdate: untilUpdate, in: &state)
            state.deferred.insert(id)
        }
    }

    /// `deferredAt` names the versions only while every deferral waits for an update; any other is judged each launch.
    static func noteDeferral(untilUpdate: Bool, in state: inout SyncBaseStore.State) {
        let wasDeferring = !state.deferred.isEmpty || state.libraryDeferred
        let allWaitForUpdate = untilUpdate && (!wasDeferring || state.deferredAt != nil)
        state.deferredAt = allWaitForUpdate ? SyncBaseStore.versions : nil
    }

    func isTooNew(_ record: SyncRecord) -> Bool {
        record.formatVersion > ProjectDocument.currentFormatVersion || record.schemaVersion > ProjectRecordCoder.schemaVersion
    }
}
