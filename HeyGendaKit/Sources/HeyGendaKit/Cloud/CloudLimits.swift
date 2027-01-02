import Foundation

/// The hosted-data limits of the Free plan and what is used (D-034, D-048; backend PLAN-LIM-01), from
/// `GET /v1/me/entitlements`: `limits.hosted_tasks` and `limits.cloud_bytes` (null on paid plans, which have no plan
/// limit yet) and `usage.hosted_tasks`, `usage.cloud_bytes`, `usage.record_bytes`. The server decides and refuses writes
/// over a limit (`422 LIMIT_REACHED`, `507 STORAGE_QUOTA_EXCEEDED`); this only shapes what Settings shows.
public struct CloudLimits: Sendable, Equatable {
    public struct Meter: Sendable, Equatable {
        public let used: Int64
        public let limit: Int64

        public init(used: Int64, limit: Int64) { self.used = used; self.limit = limit }

        /// 0...1 for a progress bar.
        public var fraction: Double { limit > 0 ? min(1, max(0, Double(used) / Double(limit))) : 0 }
        /// At or over the limit: new data of this kind stays on this device.
        public var reached: Bool { limit > 0 && used >= limit }
        /// 90 % or more used, not yet reached.
        public var nearly: Bool { !reached && limit > 0 && used * 10 >= limit * 9 }
    }

    /// Hosted tasks (live tasks in the cloud, completed included); nil when the plan has no task limit.
    public let tasks: Meter?
    /// Hosted storage in bytes (records as stored JSON plus note pictures and task files); nil without a limit.
    public let storage: Meter?
    /// The part of the storage taken by records (the rest is pictures and files), when the server says.
    public let recordBytes: Int64?

    public init(tasks: Meter?, storage: Meter?, recordBytes: Int64?) {
        self.tasks = tasks; self.storage = storage; self.recordBytes = recordBytes
    }

    /// The limits of an entitlements answer; nil when the plan has none (paid plans) or the server predates them.
    public static func parse(_ entitlements: JSONObject?) -> CloudLimits? {
        guard let e = entitlements else { return nil }
        let limits = e.object("limits") ?? [:]
        let usage = e.object("usage") ?? [:]
        let tasks = limits.int("hosted_tasks").map { Meter(used: max(0, usage.int("hosted_tasks") ?? 0), limit: $0) }
        let storage = limits.int("cloud_bytes").map { Meter(used: max(0, usage.int("cloud_bytes") ?? 0), limit: $0) }
        guard tasks != nil || storage != nil else { return nil }
        return CloudLimits(tasks: tasks, storage: storage, recordBytes: usage.int("record_bytes"))
    }

    /// The `limits` and `usage` keys shown by these meters (Settings lists any other key as it comes).
    public static let meteredKeys: Set<String> = ["hosted_tasks", "cloud_bytes", "record_bytes"]

    /// Some limit is reached: what does not fit stays on this device.
    public var reached: Bool { tasks?.reached == true || storage?.reached == true }
    /// Some limit is nearly reached.
    public var nearly: Bool { !reached && (tasks?.nearly == true || storage?.nearly == true) }

    /// "312 of 10,000 tasks"
    public static func tasksText(_ m: Meter) -> String {
        "\(m.used.formatted()) of \(m.limit.formatted()) tasks"
    }

    /// "12.3 MB of 50 MB"
    public static func storageText(_ m: Meter) -> String {
        "\(Format.bytes(m.used)) of \(Format.bytes(m.limit))"
    }

    /// What Settings says under the meters.
    public var note: String {
        if reached {
            return "A Free limit is reached. New tasks and changes that add data stay on this device and are listed in Sync issues. Reading, exporting and deleting keep working, and nothing is deleted."
        }
        if nearly { return "Almost at the Free limit. Deleting tasks, notes or pictures you no longer need frees room." }
        return "Free includes Cloud Sync within these limits."
    }

    /// Whether an API error is a plan limit (a task over the count or data over the storage).
    public static func isLimit(code: String?) -> Bool { code == "LIMIT_REACHED" || code == "STORAGE_QUOTA_EXCEEDED" }
}
