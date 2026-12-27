import Foundation

/// Other Macs' changes to projects on their way in. A zone applies only once its fetch completes and only while Reqling
/// is in front; a record this version can't read holds its whole project back, rather than leaving gaps that would read
/// as deletions; and nothing a merge resolves is written before the secrets it needs are in the Keychain.
extension LibrarySync {
    /// Applies a fetched zone. A personal zone waits for the end of its fetch, `deferringPersonal`, so every project zone
    /// it fetched is applied first, and the environments its values belong to are known (`applyPersonalAwaitingFetchEnd`).
    func apply(_ fetched: SyncFetchedZone, deferringPersonal: Bool = true) {
        guard let store else {
            return
        }
        guard isActive else {
            heldEvents.append(.zone(fetched))
            return
        }
        var fetched = fetched
        if fetched.isWhole {
            // A whole fetch reports no deletions: what synced before and is missing from it is gone.
            let present = Set(fetched.changed.map(\.id))
            fetched.deleted = store.baseIDs(in: fetched.zone).filter { !present.contains($0) }
            // Again only if this one isn't taken either.
            store.update { $0.skippedZones.remove(fetched.zone.name) }
        }
        switch fetched.zone {
        case .library:
            if role == .own {
                applyLibrary(fetched)
            }
        case .project(let id):
            store.update { $0.ownZones?.insert(id) }
            applyProject(id, fetched)
        case .personal(let id):
            guard role == .own else {
                break
            }
            if deferringPersonal {
                if fetched.isWhole {
                    // A whole delivery holds all the zone has, and an older one still waiting would bring back what's gone.
                    personalAwaitingFetchEnd.removeAll { $0.zone == fetched.zone }
                }
                personalAwaitingFetchEnd.append(fetched)
            } else {
                applyPersonal(id, fetched)
            }
        }
    }

    /// The personal zones the fetch ending delivered, after its project zones.
    func applyPersonalAwaitingFetchEnd() {
        let waiting = personalAwaitingFetchEnd
        personalAwaitingFetchEnd = []
        for fetched in waiting {
            if case .personal(let id) = fetched.zone {
                applyPersonal(id, fetched)
            }
        }
    }

    func applyHeldChanges() {
        let events = heldEvents
        heldEvents = []
        for event in events {
            switch event {
            case .zone(let fetched):
                apply(fetched)
            case .zoneDeletion(let zone, let reason):
                heldZoneDeletions.append((zone, reason))
            case .finish(let wholeDelivery, let date):
                finish(wholeDelivery: wholeDelivery, fetchedAt: date)
            case .sent(let results):
                handleSent(results)
                store?.save()
            }
        }
    }

    /// Whether anything fetched waits to be applied or judged. Nothing is sent meanwhile, since what's queued may be
    /// about to merge with it.
    var isHoldingFetchedChanges: Bool {
        !heldEvents.isEmpty || !heldZoneDeletions.isEmpty || !personalAwaitingFetchEnd.isEmpty || !legacyAwaitingFetchEnd.isEmpty
    }

    /// Whether nothing fetched for `id` may land here: removed here, held back, or deleted here with its deletion still on
    /// its way out.
    func isHeldBack(_ id: ProjectID) -> Bool {
        guard let state = store?.state else {
            return true
        }
        return state.excluded.contains(id) || state.detached.contains(id) || state.deferred.contains(id)
            || state.outgoingTombstones.contains(id) || state.outgoingZoneDeletions.contains(id)
    }

    // MARK: - Projects

    /// Whether this Mac's copy of `id`, if any, may take another Mac's changes now.
    private func canApply(to id: ProjectID, local: LibraryProject?) -> Bool {
        guard let store, !isHeldBack(id) else {
            return false
        }
        if role == .shared, !canApplyShared(to: id, local: local) {
            return false
        }
        // Someone else's project here comes from the shared database, never this account's own.
        if role == .own, local?.sharing != nil {
            return false
        }
        guard let local else {
            if store.hasBases(in: .project(id)) {
                // Synced here before but gone from the list: what changed alone would rebuild it partly, and the next
                // reconcile would then delete the rest everywhere. Fetched whole instead.
                store.forget(.project(id))
                refetchAfterFailure()
                return false
            }
            return true
        }
        // A copy outside Reqling's folder (a repository) is left alone, though it may come back. One whose files couldn't
        // all be read waits for them, since what it lacks would merge as deleted here.
        guard mayBeInScope(local), local.document != nil, isReadFully(local) else {
            skip(.project(id), of: id)
            return false
        }
        return true
    }

    private func applyProject(_ id: ProjectID, _ fetched: SyncFetchedZone) {
        do {
            try mergeProject(id, fetched)
        } catch ProjectStorageError.changedOnDisk {
            // An outside edit the library read again, telling no observer: once queued, it merges with what was fetched.
            // A shared project without bases has nothing to queue, and would only refetch.
            if role == .own || store?.hasBases(in: .project(id)) == true {
                reconcileProject(id)
            }
            do {
                try mergeProject(id, fetched)
            } catch {
                writeFailed(id, error)
            }
        } catch {
            writeFailed(id, error)
        }
    }

    /// Throws when the Keychain or the disk refused the merged project, or a file changed since the library read it.
    private func mergeProject(_ id: ProjectID, _ fetched: SyncFetchedZone) throws {
        let local = library.project(id)
        guard canApply(to: id, local: local) else {
            return
        }
        let zone = SyncZone.project(id)
        // Judged before acceptance: a record of a kind a newer version added holds its project back, not dropped.
        if fetched.changed.contains(where: isTooNew) || local?.isNewerFormat == true {
            deferProject(id, untilUpdate: true)
            return
        }
        let wasFenced = isFenced(id)
        var changed = fetched.changed.filter { isAcceptable($0, in: zone) }.compactMap { withoutOthersValues($0, in: id) }
        if local != nil {
            changed = droppingEchoes(changed)
        }
        guard !changed.isEmpty || !fetched.deleted.isEmpty else {
            // A lowered version is nothing to take, but an edit can wait for the header to raise it (`outgoingRecord`).
            if role == .own, !isFenced(id) {
                advanceBringingOver(id)
            }
            return
        }
        guard var working = workingRecords(of: id, local: local, fetched: fetched) else {
            return
        }
        // What an older Mac left here of this person's merges into `personal` instead (`mergeLegacy`), and the bases
        // keep it until it's cleared from here; the project takes the rest. In a project someone else shares, it was
        // theirs, so nothing of it is taken.
        let legacy = role == .own ? changed.filter(isLegacyPersonalData) : []
        let own = changed.filter { $0.type != .currentValues }.map(withoutPersonalData)
        let outcome = merge(own, deleted: fetched.deleted, into: &working, hasLocal: local != nil)
        let fenced = isFenced(id) || changed.contains { $0.type == .project && $0.schemaVersion >= Self.personalSchemaVersion }
        let merged = MergedProject(records: working, changed: changed, deleted: fetched.deleted, outcome: outcome)
        guard try write(merged, to: id, replacing: local?.document), mergeLegacy(legacy, of: id, fenced: fenced) else {
            noteSkipped(zone)
            return
        }
        encoded[zone] = nil
        if role == .shared {
            store?.update { $0.replacing.remove(id) }
        }
        settle(settling(changed), deleted: fetched.deleted, outcome: outcome)
        queue(outcome.resend, from: working)
        // Even when none of it was taken: a participant's edit can get in ahead of a clear, which settling then dropped.
        // An edit can also wait for the header, whether this fetch lowered its version or raised it.
        if role == .own, fetched.changed.contains(where: isLegacyPersonalData) || !wasFenced || !isFenced(id) {
            advanceBringingOver(id)
        }
    }

    /// What a project's fetch merges into: its records as this Mac holds them, or none for one new here, or one that gives
    /// way whole to the server's (`permissionDenied`) once a whole fetch says what that is; `nil` to wait, as for one
    /// this Mac couldn't encode, which applying only the server's records over would drop its own items from.
    private func workingRecords(of id: ProjectID, local: LibraryProject?, fetched: SyncFetchedZone) -> [SyncRecordID: SyncRecord]? {
        if role == .shared, store?.state.replacing.contains(id) == true {
            return fetched.isWhole ? [:] : nil
        }
        guard local != nil else {
            if role == .own, !fetched.isWhole, sharedSync?.store?.state.folders[id] != nil {
                // An environment left for later would come with the value kept from a shared one, as if just set (`adopt`).
                refetchAfterFailure()
                syncAgain()
                return nil
            }
            return [:]
        }
        return localRecords(in: .project(id))
    }

    /// `changed` without what this Mac already agrees with, such as its own saves coming back, whose only news, the
    /// server's version, goes into the bases. One carrying secret values this Mac lacks is kept, to fill them in.
    func droppingEchoes(_ changed: [SyncRecord]) -> [SyncRecord] {
        guard let store else {
            return changed
        }
        return changed.filter { record in
            guard differs(record, from: store.base(record.id)) || withheld.contains(record.id) else {
                store.setBase(from: record)
                return false
            }
            return true
        }
    }

    /// Folds the server's changes into what this Mac holds.
    func merge(
        _ changed: [SyncRecord],
        deleted: [SyncRecordID],
        into working: inout [SyncRecordID: SyncRecord],
        hasLocal: Bool
    ) -> MergeOutcome {
        guard let store else {
            return MergeOutcome()
        }
        var outcome = MergeOutcome()
        for record in changed {
            if let held = working[record.id] {
                let merged = merge(held, with: record, base: store.base(record.id))
                working[record.id] = merged
                if merged.payload != record.payload || merged.secrets != record.secrets {
                    outcome.resend.append(.save(record.id))
                }
            } else {
                // New here, or deleted here while edited there: the edit beats the deletion, whose queued send a save
                // replaces. Only a deletion actually queued counts; a record merely missing here is taken as new.
                working[record.id] = record
                if hasLocal, store.pending(record.id)?.isDeletion == true {
                    outcome.resend.append(.save(record.id))
                }
            }
        }
        let essential = deleted.first.map { ProjectRecordCoder.essentialRecords(in: $0.zone, among: working) } ?? []
        for recordID in deleted {
            if let held = working[recordID], essential.contains(recordID) || isEditedHere(held) {
                outcome.kept.insert(recordID)
                outcome.resend.append(.save(recordID))
            } else {
                working[recordID] = nil
                outcome.cleared.insert(recordID)
            }
        }
        return outcome
    }

    /// Whether this Mac's `held` copy of a record deleted elsewhere beats the deletion: never synced, or edited here since
    /// it last did, secrets included. An edit is one this Mac queued, not any difference from the base: an earlier fetch
    /// can change a record here, as removing a request changes its folder's order, which mustn't keep it.
    func isEditedHere(_ held: SyncRecord) -> Bool {
        guard let store, let base = store.base(held.id) else {
            return true
        }
        return store.pending(held.id).map { !$0.isDeletion } == true && differs(held, from: base)
    }

    /// Writes the merged project. Its records carry no values of this person's, so it stores none. `false` when its records
    /// make no project yet; throws as `mergeProject` does.
    private func write(_ merged: MergedProject, to id: ProjectID, replacing previous: ProjectDocument?) throws -> Bool {
        guard store != nil else {
            return false
        }
        do {
            let decoded = try ProjectRecordCoder.document(id, from: Array(merged.records.values), local: previous)
            // Before another Mac's change lands, every file chosen here is settled where it was chosen, and every file
            // this Mac reads a client identity from is marked, so one the change moves elsewhere can't be read there.
            lifecycle.prepareForOutsideChange(to: id, from: previous)
            if previous == nil {
                try adopt(decoded.document, storingSecrets: decoded.secrets)
                owningSync?.sharedProjectArrived(id)
            } else {
                try library.applySynced(decoded.document, storingSecrets: decoded.secrets)
            }
            revokeTrustIfScriptsChanged(in: id, from: previous, to: decoded.document)
            noteChanges(from: previous, to: decoded.document)
            if role == .shared, let previous, let written = library.document(id) {
                // Another person's edit of a saved value drops this person's current value for it, as their own edit
                // would; edits on their own Macs drop it through `personal` instead.
                library.resetCurrentValues(old: previous.allEnvironments, new: written.allEnvironments) { .environment(id, $0) }
            }
            return true
        } catch let error as SyncRecordError where previous == nil && [.missingProject, .missingDefaultEnvironment].contains(error) {
            // A project whose own records haven't all arrived, as when only some changed since the last fetch: fetched
            // whole again later, so what came meanwhile isn't lost.
            refetchAfterFailure()
            return false
        } catch is SyncRecordError {
            deferProject(id, untilUpdate: false)
            return false
        } catch {
            // The library may have read the project again, with any outside edit.
            encoded[.project(id)] = nil
            settleWritten(merged, in: id)
            if case ProjectStorageError.changedOnDisk = error {
                // Refused before any script landed, so one that differs now was edited outside, which asks nothing.
                throw error
            }
            revokeTrustIfScriptsChanged(in: id, from: previous, to: library.document(id))
            throw error
        }
    }

    /// Nothing refused is lost: it's all fetched again later.
    private func writeFailed(_ id: ProjectID, _ error: any Error) {
        refetchAfterFailure()
        noteSkipped(.project(id))
        report("Changes to \(name(of: .project(id))) from another Mac couldn't be saved here: \(error.localizedDescription)")
    }

    /// Whether `record` is a kind this zone may hold, under a name Reqling writes for it; anything else is ignored.
    func isAcceptable(_ record: SyncRecord, in zone: SyncZone) -> Bool {
        guard record.id.zone == zone, record.type.belongs(in: zone) else {
            return false
        }
        switch record.type {
        case .project: return record.id.name == SyncRecordID.projectName
        case .folder, .request: return RequestNodeID(string: record.id.name)?.description == record.id.name
        case .environment: return EnvironmentID(string: record.id.name)?.description == record.id.name
        case .currentValues: return LibraryRecordCoder.scope(of: record.id) != nil
        case .globalEnvironment: return record.id == LibraryRecordCoder.globalRecordID
        case .projectTombstone: return LibraryRecordCoder.tombstonedProject(record.id) != nil
        case .personalSecrets: return LibraryRecordCoder.secretsEnvironment(record.id) != nil
        }
    }

    /// `held` and `remote` merged field by field over `base`; a field both changed takes the later edit, both edits'
    /// times read on the server's clock.
    func merge(_ held: SyncRecord, with remote: SyncRecord, base: SyncBaseStore.Base?) -> SyncRecord {
        guard let store else {
            return remote
        }
        let localEdit = store.pendingEdit(remote.id).flatMap { $0 > Self.undated ? $0.addingTimeInterval(-clockSkew) : nil } ?? .distantPast
        let localIsNewer = localEdit > remote.trustedEditedAt
        var merged = remote
        let merger = SyncJSONMerge(digester: store.digester, localIsNewer: localIsNewer)
        merged.payload = merger.merge(base: base?.tree.json, local: held.payload, remote: remote.payload)
        merged.secrets = mergeSecrets(held.secrets, remote.secrets, base: base?.secrets ?? [:], localIsNewer: localIsNewer)
        return merged
    }

    /// Secrets merge key by key. A missing value means this side has none, never that it was deleted: a secret goes away
    /// with its variable, in the payload.
    private func mergeSecrets(
        _ local: [String: String]?,
        _ remote: [String: String]?,
        base: [String: String],
        localIsNewer: Bool
    ) -> [String: String]? {
        guard let local, let remote, let store else {
            return remote ?? local
        }
        var merged: [String: String] = [:]
        for key in Set(local.keys).union(remote.keys) {
            guard let mine = local[key] else {
                merged[key] = remote[key]
                continue
            }
            guard let theirs = remote[key], theirs != mine else {
                merged[key] = mine
                continue
            }
            let was = base[store.digester.digest("secret-key:" + key)]
            if store.digester.digest("secret:" + mine) == was {
                merged[key] = theirs
            } else if store.digester.digest("secret:" + theirs) == was {
                merged[key] = mine
            } else {
                merged[key] = localIsNewer ? mine : theirs
            }
        }
        return merged
    }

    /// Asks about trust again when another Mac changed the scripts, even in a save that failed part way: the next one would
    /// find those it left unchanged. `document` is what's here now, `nil` when it can't be read. A folder adopted again may
    /// carry trust from before it fell off the list, which covered scripts that may since have changed.
    private func revokeTrustIfScriptsChanged(in id: ProjectID, from previous: ProjectDocument?, to document: ProjectDocument?) {
        let scripts = document?.allScripts
        let changedScripts = previous.map { $0.allScripts != scripts } ?? (scripts?.isEmpty == false)
        if changedScripts, lifecycle.workspace.projectState(id).scriptTrust == .trusted {
            lifecycle.workspace.updateProject(id) { $0.scriptTrust = .unknown }
        }
    }

    /// Notes the requests that left or arrived.
    private func noteChanges(from previous: ProjectDocument?, to document: ProjectDocument) {
        let id = document.id
        let before = Set(previous?.allRequests.map(\.0.id) ?? [])
        let after = Set(document.allRequests.map(\.0.id))
        removedRequests[id, default: []].formUnion(before.subtracting(after))
        addedRequests[id, default: []].formUnion(after.subtracting(before))
    }

    /// Queues what a merge sends back. A merged edit keeps the time of the edit here it carries, so it doesn't look newer
    /// than an edit another Mac made since.
    func queue(_ changes: [SyncPendingChange], from records: [SyncRecordID: SyncRecord]) {
        guard let store, !changes.isEmpty else {
            return
        }
        for case .save(let id) in changes {
            store.notePending(id, fingerprint: records[id].map(contentFingerprint), at: store.pendingEdit(id) ?? now())
        }
        transport.enqueue(changes)
    }
}

/// What merging a fetched zone decided beyond the records it wrote.
struct MergeOutcome {
    /// Changes to send back: merged records the server lacks, and edits that beat a deletion.
    var resend: [SyncPendingChange] = []
    /// Records deleted elsewhere that an edit here keeps, or that the project can't be made without.
    var kept: Set<SyncRecordID> = []
    /// Records deleted elsewhere that go here too: unchanged here since they last synced, or deleted here as well.
    var cleared: Set<SyncRecordID> = []
}
