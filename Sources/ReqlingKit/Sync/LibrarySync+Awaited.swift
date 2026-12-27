import Foundation

/// What the server lists in a project's or folder's order but hasn't sent this Mac there yet (`SyncBaseStore.Base.awaited`):
/// a project can arrive over several fetches, its order first.
extension LibrarySync {
    /// A project's `records` with each awaited ID back where the server lists it. This Mac's own order holds only what's
    /// here, which would merge, and go out, as an edit taking the rest out of the order on every Mac.
    func listingAwaited(_ records: [SyncRecordID: SyncRecord]) -> [SyncRecordID: SyncRecord] {
        var result = records
        for (id, record) in records {
            guard let base = store?.base(id), let awaited = base.awaited, let listed = base.orders,
                  let held = ProjectRecordCoder.orders(in: record) else {
                continue
            }
            for (key, order) in held {
                let placed = Self.order(order, placing: awaited, as: listed[key] ?? [])
                if placed != order {
                    ProjectRecordCoder.setOrder(placed, forKey: key, in: &result[id, default: record])
                }
            }
        }
        return result
    }

    /// `order` with each of `awaited` it lacks after what it follows in `listed`.
    private static func order(_ order: [String], placing awaited: Set<String>, as listed: [String]) -> [String] {
        let present = Set(order)
        var remaining = awaited
        var following: [String?: [String]] = [:]
        var predecessor: String?
        for id in listed {
            if present.contains(id) {
                predecessor = id
            } else if remaining.remove(id) != nil {
                following[predecessor, default: []].append(id)
            }
        }
        return (following[nil] ?? []) + order.flatMap { [$0] + (following[$0] ?? []) }
    }
}
