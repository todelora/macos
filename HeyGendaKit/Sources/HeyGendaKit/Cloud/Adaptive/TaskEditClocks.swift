import Foundation
import GRDB

/// When each field and collection item of a task was edited on this device (automatic conflict resolution, BL-098).
/// The server keeps the later edit of a field changed on two devices, so the time must be the original local edit, not
/// the upload: it is stamped in the same transaction as the edit (corrected by the server's clock offset), kept in the
/// database (`edit_clocks`) through retries and restarts, composed per key while several edits wait in one outbox row,
/// and forgotten once the server acknowledged it. Keys follow the push contract: `title`, `subtasks/<id>`, …; `*` is
/// the latest edit of the task (its `edited_at`). Same rules as Windows `TaskEditClocks`.
public enum TaskEditClocks {
    public static let whole = "*"
    public static let maxKeys = 1000
    /// Arrays merged per item id by the server; the rest are fields.
    public static let collections: Set<String> = ["subtasks", "reminders", "attachments"]
    /// Server time minus this device's time (from the last heartbeat), in seconds; kept with the data it corrects.
    public static let offsetKey = "sync.clockOffset"

    // MARK: - Pure rules

    /// The keys an edit from `before` to `after` touches: changed top-level fields (not `modifiedUtc`, which every edit
    /// changes), and each added, changed or removed collection item by id. A create or delete touches only `*`.
    public static func changedKeys(before: JSONObject?, after: JSONObject?) -> [String] {
        guard let before, let after else { return before == nil && after == nil ? [] : [whole] }
        var keys: [String] = []
        for key in Set(before.keys).union(after.keys).sorted() where key != "modifiedUtc" {
            if collections.contains(key) {
                let a = items(key, before[key]), b = items(key, after[key])
                for itemId in Set(a.keys).union(b.keys).sorted() {
                    let same = a[itemId].flatMap { x in b[itemId].map { JSONValue.sameValue(.object(x), .object($0)) } } ?? false
                    if !same { keys.append(key + "/" + itemId) }
                }
            } else if !JSONValue.sameValue(before[key], after[key]) {
                keys.append(key)
            }
        }
        if !keys.isEmpty { keys.append(whole) }
        return keys
    }

    /// A collection's items by id, without per-device reminder state.
    public static func items(_ field: String, _ array: JSONValue?) -> [String: JSONObject] {
        var map: [String: JSONObject] = [:]
        for item in array?.array ?? [] {
            guard var o = item.object, let id = o.string("id") else { continue }
            if field == "reminders" { TaskReminder.deviceLocalKeys.forEach { o.removeValue(forKey: $0) } }
            map[id] = o
        }
        return map
    }

    /// The fields of `local` (wire form) that differ from the server copy: removed fields are null, changed collections
    /// whole arrays, `modifiedUtc` rides along. Nil when nothing the cloud keeps changed. A patch under automatic
    /// resolution must carry only what this device changed: an unchanged field would override a newer edit elsewhere.
    public static func autoDiff(remote: JSONObject?, local: JSONObject) -> JSONObject? {
        guard let remote else { return local }
        var patch: JSONObject = [:]
        for key in Set(remote.keys).union(local.keys) where key != "modifiedUtc" && key != "id" {
            if collections.contains(key) {
                let a = items(key, remote[key]), b = items(key, local[key])
                let same = a.count == b.count && a.allSatisfy { id, x in b[id].map { JSONValue.sameValue(.object(x), .object($0)) } ?? false }
                    && order(remote[key]) == order(local[key])
                if !same { patch[key] = local[key] ?? .array([]) }
            } else if !JSONValue.sameValue(remote[key], local[key]) {
                patch[key] = local[key] ?? .null
            }
        }
        if patch.isEmpty { return nil }
        patch["id"] = local["id"]
        if let m = local["modifiedUtc"] { patch["modifiedUtc"] = m }
        return patch
    }

    private static func order(_ array: JSONValue?) -> [String] { (array?.array ?? []).compactMap { $0.object?.string("id") } }

    private static let formatter: ISO8601DateFormatter = {
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return f
    }()

    /// UTC instant with milliseconds (RFC 3339).
    public static func format(_ date: Date) -> String { formatter.string(from: date) }

    // MARK: - Storage (same transaction as the edit)

    static func createTable(in db: Database) throws {
        try db.execute(sql: "CREATE TABLE edit_clocks(task_id TEXT NOT NULL, key TEXT NOT NULL, at REAL NOT NULL, PRIMARY KEY(task_id, key))")
    }

    /// The clock offset measured at the last heartbeat (0 before one).
    public static func offset(in db: Database) throws -> TimeInterval {
        try Store.value(offsetKey, in: db).flatMap(Double.init) ?? 0
    }

    /// Stamps a local write of one task (before, after; nil when created or deleted).
    static func stamp(_ taskId: String, before: JSONObject?, after: JSONObject?, now: Date = Date(), in db: Database) throws {
        let keys = changedKeys(before: before.map { Wire.outgoing(.task, $0) }, after: after.map { Wire.outgoing(.task, $0) })
        guard !keys.isEmpty else { return }
        try record(taskId, keys: keys, at: now.addingTimeInterval(try offset(in: db)), in: db)
    }

    /// Stamps the keys; never backwards: a later save of the same key is a later edit even if the clock offset moved.
    static func record(_ taskId: String, keys: [String], at: Date, in db: Database) throws {
        let existing = try stamps(taskId, in: db)
        for key in keys {
            var t = at.timeIntervalSince1970
            if let old = existing[key]?.timeIntervalSince1970, old >= t { t = old + 0.001 }
            try db.execute(sql: "INSERT OR REPLACE INTO edit_clocks(task_id, key, at) VALUES (?, ?, ?)", arguments: [taskId, key, t])
        }
        let count = try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM edit_clocks WHERE task_id = ?", arguments: [taskId]) ?? 0
        if count > maxKeys {
            try db.execute(sql: """
                DELETE FROM edit_clocks WHERE task_id = ? AND key IN (
                  SELECT key FROM edit_clocks WHERE task_id = ? AND key <> '*' ORDER BY at LIMIT ?)
                """, arguments: [taskId, taskId, count - maxKeys])
        }
    }

    /// The stamps of a task (empty when none are known).
    public static func stamps(_ taskId: String, in db: Database) throws -> [String: Date] {
        var out: [String: Date] = [:]
        for row in try Row.fetchAll(db, sql: "SELECT key, at FROM edit_clocks WHERE task_id = ?", arguments: [taskId]) {
            out[row["key"]] = Date(timeIntervalSince1970: row["at"])
        }
        return out
    }

    /// The task's edit time, stamped once when unknown (a change queued before this version): the task's own modified
    /// time corrected by the current offset, never later than now, and kept from then on so retries send the same time.
    static func whole(_ taskId: String, modified: Date?, now: Date = Date(), in db: Database) throws -> Date {
        if let at = try stamps(taskId, in: db)[whole] { return at }
        let off = try offset(in: db)
        let corrected = now.addingTimeInterval(off)
        var stamp = modified.map { $0.addingTimeInterval(off) } ?? corrected
        if stamp > corrected { stamp = corrected }
        try record(taskId, keys: [whole], at: stamp, in: db)
        return try stamps(taskId, in: db)[whole] ?? stamp
    }

    /// The server acknowledged these stamps: forget them, unless the key was edited again since.
    static func forget(_ taskId: String, sent: [String: Date], in db: Database) throws {
        let now = try stamps(taskId, in: db)
        for (key, at) in sent where (now[key].map { $0 <= at } ?? false) {
            try db.execute(sql: "DELETE FROM edit_clocks WHERE task_id = ? AND key = ?", arguments: [taskId, key])
        }
    }

    /// Drops a task's stamps (deleted, or nothing left to send).
    static func drop(_ taskId: String, in db: Database) throws {
        try db.execute(sql: "DELETE FROM edit_clocks WHERE task_id = ?", arguments: [taskId])
    }
}
