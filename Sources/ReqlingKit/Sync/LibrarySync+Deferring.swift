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

    /// Lifts every deferral. What came meanwhile was skipped, whichever fetch brought it, so deletions wait for the whole one
    /// this needs.
    func liftDeferrals(in store: SyncBaseStore) {
        store.update { state in
            let held = state.deferred.flatMap { [SyncZone.project($0), .personal($0)] } + (state.libraryDeferred ? [.library] : [])
            state.skippedZones.formUnion(held.map(\.name))
            state.deferred = []
            state.libraryDeferred = false
        }
    }

    /// Leaves a change fetched for `zone` until `id` can take it, when it's fetched again (`refetchIfUnread`).
    func skip(_ zone: SyncZone, of id: ProjectID) {
        store?.update { $0.unreadProjects.insert(id) }
        noteSkipped(zone)
    }

    /// Notes that a change fetched for `zone` wasn't taken, which only a whole fetch brings again. The server deletes
    /// whatever version it holds, so this Mac's deletions there wait for that (`shouldSend`): the change may be an edit
    /// that beats one. Only where a refetch is sure to follow, or they would wait for good.
    func noteSkipped(_ zone: SyncZone) {
        store?.update { $0.skippedZones.insert(zone.name) }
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
