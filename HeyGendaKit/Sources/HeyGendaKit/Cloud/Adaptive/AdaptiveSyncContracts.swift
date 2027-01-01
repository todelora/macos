import Foundation

/// Adaptive sync (BL-098, backend ADR 0009): the wire shapes of the heartbeat, the account's preference and the push
/// `sync_hint`. Same rules as the Windows client (`HeyGenda.Core.Cloud.Adaptive.AdaptiveSyncContracts`).

/// Adaptive (the default) or Realtime.
public enum SyncMode: String, Sendable, CaseIterable {
    case adaptive = "Adaptive"
    case realtime = "Realtime"
}

/// The account's sync preference (settings namespace `sync.preferences`): the mode and the regular interval of
/// Adaptive mode (5, 15, 30 or 60 minutes; default 15). Only the user changes it; the server's effective policy never
/// overwrites it.
public struct SyncPreference: Sendable, Equatable {
    public static let intervals = [5, 15, 30, 60]
    public static let `default` = SyncPreference(mode: .adaptive, intervalMinutes: 15)

    public var mode: SyncMode
    public var intervalMinutes: Int

    public init(mode: SyncMode, intervalMinutes: Int) {
        self.mode = mode
        self.intervalMinutes = SyncPreference.intervals.contains(intervalMinutes) ? intervalMinutes : 15
    }

    /// A settings document's `data`; missing or unknown values give the defaults (as the server does).
    public static func parse(_ data: JSONObject?) -> SyncPreference {
        let mode: SyncMode = data?.string("mode") == "Realtime" ? .realtime : .adaptive
        let minutes = data?.int("intervalMinutes").map(Int.init) ?? 15
        return SyncPreference(mode: mode, intervalMinutes: minutes)
    }

    public var json: JSONObject { ["mode": .string(mode.rawValue), "intervalMinutes": .int(Int64(intervalMinutes))] }
}

/// What the server offers this device now (heartbeat `capabilities`). All false on an older server.
public struct SyncCapabilities: Sendable, Equatable {
    public var adaptive: Bool
    public var autoResolve: Bool
    public var events: Bool
    public static let none = SyncCapabilities(adaptive: false, autoResolve: false, events: false)
    public init(adaptive: Bool, autoResolve: Bool, events: Bool) { self.adaptive = adaptive; self.autoResolve = autoResolve; self.events = events }
}

/// The server's effective policy (heartbeat `policy`). Bounded and expiring: honoured until `expiresAt`, kept in memory
/// only, never stored as the user's preference.
public struct SyncPolicy: Sendable, Equatable {
    public var state: String
    public var syncInterval: TimeInterval
    public var heartbeatInterval: TimeInterval
    public var uploadDebounceMin: TimeInterval
    public var uploadDebounceMax: TimeInterval
    public var eventsChannel: Bool
    public var conflictInterval: TimeInterval
    public var conflictBoost: TimeInterval
    public var expiresAt: Date

    /// 0/0 debounce: uploads wait for the next regular sync (batching).
    public var batches: Bool { uploadDebounceMax <= 0 }

    public static func parse(_ p: JSONObject?) -> SyncPolicy? {
        guard let p, let expires = Instant.parse(p.string("expires_at")) else { return nil }
        let sync = seconds(p["sync_interval_seconds"])
        guard sync > 0 else { return nil }
        let min = millis(p["upload_debounce_min_ms"])
        let max = Swift.max(millis(p["upload_debounce_max_ms"]), min)
        let ci = seconds(p["conflict_interval_seconds"]), cb = seconds(p["conflict_boost_seconds"])
        return SyncPolicy(state: p.string("state") ?? "single_device", syncInterval: sync, heartbeatInterval: seconds(p["heartbeat_interval_seconds"]),
                          uploadDebounceMin: min, uploadDebounceMax: max, eventsChannel: p.string("channel") == "events",
                          conflictInterval: ci > 0 ? ci : 30, conflictBoost: cb > 0 ? cb : 600, expiresAt: expires)
    }

    /// Whole seconds, at most a day; 0 when absent or not positive.
    static func seconds(_ v: JSONValue?) -> TimeInterval {
        guard let n = v?.double, n.isFinite, n > 0 else { return 0 }
        return Swift.min(n.rounded(.towardZero), 86_400)
    }

    /// Milliseconds as seconds, at most 10 minutes; 0 when absent or not positive.
    static func millis(_ v: JSONValue?) -> TimeInterval {
        guard let n = v?.double, n.isFinite, n > 0 else { return 0 }
        return Swift.min(n.rounded(.towardZero), 600_000) / 1000
    }
}

/// One heartbeat answer.
public struct HeartbeatResult: Sendable, Equatable {
    public var serverTime: Date
    public var capabilities: SyncCapabilities
    public var preference: SyncPreference?
    public var policy: SyncPolicy?
    public var foregroundDevices: Int
    public var changesPending: Bool?

    public static func parse(_ body: JSONObject) -> HeartbeatResult? {
        guard let serverTime = Instant.parse(body.string("server_time")) else { return nil }
        let caps = body.object("capabilities")
        var preference: SyncPreference?
        if let p = body.object("preference") {
            preference = SyncPreference(mode: p.string("mode") == "realtime" ? .realtime : .adaptive,
                                        intervalMinutes: p.int("interval_minutes").map(Int.init) ?? 15)
        }
        return HeartbeatResult(serverTime: serverTime,
                               capabilities: SyncCapabilities(adaptive: caps?.bool("adaptive") == true, autoResolve: caps?.bool("auto_resolve") == true,
                                                              events: caps?.bool("events") == true),
                               preference: preference, policy: SyncPolicy.parse(body.object("policy")),
                               foregroundDevices: body.int("foreground_devices").map(Int.init) ?? 1,
                               changesPending: body.bool("changes_pending"))
    }
}

/// Push response `sync_hint`: an automatic merge met a concurrent change. Pull now, then sync every `interval` for
/// `duration`, then the preference again. Bounded; never retried in a loop.
public struct SyncHint: Sendable, Equatable {
    public var pullNow: Bool
    public var interval: TimeInterval
    public var duration: TimeInterval

    public static func parse(_ h: JSONObject?) -> SyncHint? {
        guard let h else { return nil }
        let interval = SyncPolicy.seconds(h["interval_seconds"])
        let duration = SyncPolicy.seconds(h["duration_seconds"])
        return SyncHint(pullNow: h.bool("pull_now") == true,
                        interval: interval > 0 ? Swift.max(interval, 10) : 30,
                        duration: duration > 0 ? Swift.min(duration, 3600) : 600)
    }
}
