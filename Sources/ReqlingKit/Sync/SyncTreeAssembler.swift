import Foundation

/// Builds a project's folder tree from records that each name only their parent. Two Macs' edits can leave an item
/// whose folder is gone, or two folders each inside the other; the repairs here are deterministic, so every Mac that
/// applies the same records builds the same tree, and uploading a repair converges rather than flipping back and forth.
struct SyncTreeAssembler {
    /// Each folder's parent (`nil` for the top level) and its children's order.
    var folders: [RequestNodeID: (parent: RequestNodeID?, order: [RequestNodeID])]
    /// Each request's parent.
    var requests: [RequestNodeID: RequestNodeID?]
    var rootOrder: [RequestNodeID]

    /// The top-level nodes, built bottom-up by `make` from each ID and its built children.
    ///
    /// An item whose parent isn't a folder here moves to the top level. A folder that can't reach the top level is in a
    /// cycle, which is broken by moving its lowest-ID folder there. Nesting deeper than `maxDepth` is refused.
    mutating func assemble(
        maxDepth: Int,
        make: (RequestNodeID, [RequestNode]) -> RequestNode?
    ) throws -> [RequestNode] {
        repairParents()
        var children: [RequestNodeID?: [RequestNodeID]] = [:]
        for (id, folder) in folders {
            children[folder.parent, default: []].append(id)
        }
        for (id, parent) in requests {
            children[parent, default: []].append(id)
        }
        func build(_ parent: RequestNodeID?, depth: Int) throws -> [RequestNode] {
            guard depth <= maxDepth else {
                throw SyncRecordError.tooDeep
            }
            let order = parent.map { folders[$0]?.order ?? [] } ?? rootOrder
            return try ProjectRecordCoder.ordered(children[parent] ?? [], by: order).compactMap { id in
                var nested: [RequestNode] = []
                if folders[id] != nil {
                    nested = try build(id, depth: depth + 1)
                }
                return make(id, nested)
            }
        }
        return try build(nil, depth: 0)
    }

    /// Points every parent at a folder that exists and leads to the top level.
    private mutating func repairParents() {
        for (id, parent) in requests where parent.map({ folders[$0] == nil }) ?? false {
            requests[id] = .some(nil)
        }
        for (id, folder) in folders where folder.parent.map({ folders[$0] == nil }) ?? false {
            folders[id]?.parent = nil
        }
        // Every folder is followed once, so thousands of cycles, or one long chain, take no longer than as many folders
        // in order. Breaking a cycle also frees the folders that hang off it.
        var followed: Set<RequestNodeID> = []
        for start in folders.keys {
            var path: [RequestNodeID] = []
            var next: RequestNodeID? = start
            while let id = next, followed.insert(id).inserted {
                path.append(id)
                next = folders[id]?.parent
            }
            // Back on this path, not at the top level or on one followed before.
            if let id = next, let first = path.firstIndex(of: id), let lowest = path[first...].min(by: { $0.description < $1.description }) {
                folders[lowest]?.parent = nil
            }
        }
    }
}
