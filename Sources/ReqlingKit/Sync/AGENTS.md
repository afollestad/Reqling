## iCloud Sync

These instructions cover `Sources/ReqlingKit/Sync/`: the records, the merge, what sync keeps on this Mac, and the coordinator (`LibrarySync`) behind its transport.

- **Put every record field in `encryptedValues`, under a fixed name.** Field names are plaintext schema that Production can never lose, so never derive one from a variable, key, or ID.
- **Bump `ProjectRecordCoder.schemaVersion` whenever a synced model gains or renames an encoded key, or data moves between records,** with `SyncRecordCoderTests.testThePayloadSchemaMatchesItsVersion`; an older Mac then holds the project back instead of stripping the field or writing it back where it was.
- **Keep this person's own data, secret values and current values, out of a project's zone;** they go in its `personal` zone (`LibrarySync+PersonalData.swift`), so the project's zone can be shared without them.
- **Branch on `LibrarySync.role` wherever a path touches a project's zone.** The own coordinator skips projects others share (`LibraryProject.sharing`), and the shared one never saves or deletes a zone, uploads one it lacks bases for, or takes an owner's personal data (`LibrarySync+Sharing.swift`).
- **Keep no secret value or plaintext content under the sync directory,** except `Backup/`, the copy of files already on disk a first sync takes. Bases are `SyncDigester` digests and the IDs a record lists its items by, and server records are kept only as their opaque system fields.
- **Never send a secret as blank.** A Keychain that can't be read sends no secrets, a value this Mac lacks is left out (`LibraryRecordCoder.secretsRecord`), and a record lacking one the server holds sends none until a fetch fills it in (`LibrarySync.sendable(_:)`). An environment record's empty `secrets` is the one exception: it clears what the record held before `personal`, once that's safe there or someone else saved it.
- **In this account's own projects, never save an environment without `secrets` over a version someone else saved** (`Base.isOthers`). The server keeps the values they wrote, now under this account's name, and its Macs take them.
- **Never infer a deletion from something missing.** Deletions go out only for a project read without issues, another Mac's changes wait while one isn't, and a zone deletion trashes a project only with its tombstone (`LibrarySync.finishFetching`).
- **Apply another Mac's changes only through the library's sync entry points** (`Sources/ReqlingKit/Storage/AGENTS.md`), never `mutate`, which would send them back.
- **Never log a record, payload, or secret;** interpolate anything else as `.private`, and describe transport errors in fixed text.
