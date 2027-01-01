import Foundation
import GRDB

/// Cloud Sync of Todelora Spaces (BL-091; same rules as Windows `CloudSyncEngine`): configurations and items sync like
/// any record; these are the Space-specific answers. No conflict copies are made for Spaces.
enum SpaceSync {
    /// Links waiting for the cloud's tag of an adopted Space: `[[fromTagId, toTagId], …]` in the key-value table.
    static let pendingMovesKey = "spaces.pendingMoves"

    /// A conflict on a Space record. A configuration the cloud already has (ALREADY_EXISTS: another device enabled the
    /// same Space first) is adopted and the tasks this device put in the Space move to the cloud's tag, so they stay in
    /// it; an item edited on both sides keeps this device's edit on top of the newer version; deleted elsewhere means
    /// deleted here too (tags, links and tasks stay).
    static func conflict(_ row: OutboxRow, _ result: JSONObject, in db: Database) throws {
        let current = result.object("current")
        guard result.bool("current_deleted") != true, let current, let remote = current.object(row.kind.envelopeKey),
              let version = current.int("version") else {
            if row.kind == .spaceConfig { try dropItems(ofSpace: row.id, in: db) }
            try Store.tombstone(row.kind, row.id, in: db, record: false)
            return
        }
        if row.kind == .spaceConfig {
            let local = try Store.record(.spaceConfig, row.id, in: db).map { SpaceConfig(json: $0.json) }
            try Store.put(.spaceConfig, remote, in: db, record: false)
            try Store.setSynced(.spaceConfig, row.id, version: version, remote: remote, in: db)
            guard let local else { return }
            let server = SpaceConfig(json: remote)
            try moveLinks(from: local.tagId, to: server.tagId, in: db)
            for c in local.categories {
                if let winner = server.categories.first(where: { $0.key == c.key }) { try moveLinks(from: c.tagId, to: winner.tagId, in: db) }
            }
            return
        }
        // An item: the newer version becomes the base and this device's edit goes again as a patch on it.
        try Store.setSynced(row.kind, row.id, version: version, remote: remote, in: db)
        if let mine = try Store.record(row.kind, row.id, in: db), mine.deletedUtc == nil { try Store.enqueue(row.kind, row.id, in: db) }
    }

    /// The items of a deleted Space go with it on this device (the cloud deletes them itself).
    static func dropItems(ofSpace spaceId: String, in db: Database) throws {
        for r in try Store.records(.spaceItem, in: db) where SpaceItem(json: r.json).spaceId == spaceId {
            try Store.tombstone(.spaceItem, r.id, in: db, record: false)
            try db.execute(sql: "DELETE FROM outbox WHERE kind = ? AND id = ?", arguments: [Kind.spaceItem.rawValue, r.id])
        }
    }

    /// Moves the live task links of one tag to another (derived link ids, so the same move on several devices
    /// converges). When the target tag has not arrived yet, the move waits for the next pull.
    static func moveLinks(from: String, to: String, in db: Database) throws {
        guard from != to else { return }
        guard let target = try Store.record(.tag, to, in: db), target.deletedUtc == nil else {
            var moves = try pendingMoves(in: db)
            if !moves.contains([from, to]) { moves.append([from, to]) }
            try savePendingMoves(moves, in: db)
            return
        }
        let fromLive = try Store.record(.tag, from, in: db).map { $0.deletedUtc == nil } ?? false
        let now = Date()
        for r in try Store.records(.tagLink, in: db) {
            let link = TagLink(json: r.json)
            guard link.tagId == from, !link.removed, link.objectType == SpaceRules.taskObject else { continue }
            let id = TagRules.linkId(tagId: to, objectType: SpaceRules.taskObject, objectRef: link.objectRef)
            let existing = try Store.record(.tagLink, id, in: db).flatMap { $0.deletedUtc == nil ? TagLink(json: $0.json) : nil }
            if existing == nil || existing?.removed == true {
                var moved = existing ?? TagLink(tagId: to, objectType: SpaceRules.taskObject, objectRef: link.objectRef, now: now)
                moved.removed = false
                moved.json["modifiedUtc"] = Instant.json(now)
                try Store.put(.tagLink, moved.json, in: db)
            }
            if fromLive {
                var old = link
                old.removed = true
                old.json["modifiedUtc"] = Instant.json(now)
                try Store.put(.tagLink, old.json, in: db)
            }
        }
    }

    /// Moves the links that waited for an adopted Space's tag (after a pull brought it).
    static func finishMoves(in db: Database) throws {
        let moves = try pendingMoves(in: db)
        guard !moves.isEmpty else { return }
        var left: [[String]] = []
        for m in moves where m.count == 2 {
            if try Store.record(.tag, m[1], in: db).map({ $0.deletedUtc == nil }) == true {
                try moveLinks(from: m[0], to: m[1], in: db)
            } else {
                left.append(m)
            }
        }
        try savePendingMoves(left, in: db)
    }

    static func pendingMoves(in db: Database) throws -> [[String]] {
        guard let text = try Store.value(pendingMovesKey, in: db), let list = (try? JSONValue.parse(text))?.array else { return [] }
        return list.compactMap { $0.array?.compactMap(\.string) }
    }

    static func savePendingMoves(_ moves: [[String]], in db: Database) throws {
        try Store.setValue(moves.isEmpty ? nil : JSONValue.array(moves.map { .array($0.map(JSONValue.string)) }).text, for: pendingMovesKey, in: db)
    }

    /// The cloud refused to delete a tag a Space uses (TAG_IN_USE): the tag comes back from its last cloud copy, and the
    /// next pull downloads everything again so its links come back too (nothing is lost; unsent changes stay queued).
    static func restoreTag(_ row: OutboxRow, in db: Database) throws {
        guard let r = try Store.record(.tag, row.id, in: db), let remote = r.remote else { return }
        try Store.put(.tag, remote, in: db, record: false)
        try Store.addIssue(.tag, row.id, title: "Tag “\(Tag(json: remote).name)”",
                           message: "It was not deleted: a Space uses it. Delete or change the Space first; renaming the tag is fine.", in: db)
        try Store.setValue(nil, for: SyncEngine.cursorKey, in: db)
    }
}
