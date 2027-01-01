import Foundation

/// When to sync, upload, send a heartbeat and keep the event stream open (BL-098, backend ADR 0009). Pure decisions
/// over the last heartbeat: the server's policy is honoured until it expires, then (or when the server does not know
/// adaptive sync: 404 or `capabilities.adaptive` false) the existing schedule applies again: a sync every
/// `legacyInterval` and a few seconds after a local change. Nothing here is persisted. Same rules as Windows.
public struct AdaptiveSchedule: Sendable {
    /// Upload delay after a local change on the existing schedule.
    public static let legacyUploadDelay: TimeInterval = 4
    /// Re-probe an older server (404) this often, so an upgraded server is found without a restart.
    public static let unsupportedProbe: TimeInterval = 3600
    /// Heartbeat while adaptive sync is switched off on the server (`capabilities.adaptive` false).
    public static let disabledProbe: TimeInterval = 1800
    /// Heartbeat interval before the first answer and when a policy states none.
    public static let defaultHeartbeat: TimeInterval = 300

    public var legacyInterval: TimeInterval
    /// nil: not asked yet; false: the server has no adaptive sync (404 or switched off).
    public private(set) var supported: Bool?
    public private(set) var capabilities = SyncCapabilities.none
    public private(set) var policy: SyncPolicy?
    public private(set) var serverPreference: SyncPreference?
    /// Server time minus this device's time, measured at the last heartbeat (half the round trip allowed for).
    public private(set) var clockOffset: TimeInterval = 0
    public private(set) var lastHeartbeat: Date?
    public private(set) var boostUntil: Date?
    public private(set) var boostInterval: TimeInterval = 0
    public private(set) var eventsBlockedUntil: Date = .distantPast
    private var notFound = false

    public init(legacyInterval: TimeInterval) { self.legacyInterval = legacyInterval }

    public mutating func apply(_ result: HeartbeatResult, sentAt: Date, receivedAt: Date) {
        lastHeartbeat = receivedAt
        notFound = false
        let rtt = max(0, receivedAt.timeIntervalSince(sentAt))
        clockOffset = result.serverTime.timeIntervalSince(sentAt.addingTimeInterval(rtt / 2))
        capabilities = result.capabilities
        serverPreference = result.preference
        supported = result.capabilities.adaptive
        // Expiry is the server's clock: kept in this device's time so a skewed clock neither shortens nor extends it.
        if result.capabilities.adaptive, var p = result.policy {
            p.expiresAt = p.expiresAt.addingTimeInterval(-clockOffset)
            policy = p
        } else {
            policy = nil
        }
    }

    /// The heartbeat endpoint does not exist (404): an older server. The existing schedule stays.
    public mutating func unsupported(_ now: Date) {
        lastHeartbeat = now
        notFound = true
        supported = false
        policy = nil
        capabilities = .none
    }

    /// The policy in force now, or nil when it expired or there is none.
    public func active(_ now: Date) -> SyncPolicy? {
        guard let p = policy, now < p.expiresAt else { return nil }
        return p
    }

    public func boosted(_ now: Date) -> Bool { boostUntil.map { now < $0 } ?? false }

    public mutating func boost(_ hint: SyncHint, _ now: Date) {
        let interval = active(now)?.conflictInterval ?? hint.interval
        boostInterval = min(hint.interval, interval)
        boostUntil = now.addingTimeInterval(hint.duration)
    }

    public func syncInterval(_ now: Date) -> TimeInterval {
        let regular = active(now)?.syncInterval ?? legacyInterval
        return boosted(now) && boostInterval < regular ? boostInterval : regular
    }

    /// How long a local change waits before it is uploaded; nil: until the next regular sync (batching).
    public func uploadDelay(_ now: Date, random: Double = Double.random(in: 0..<1)) -> TimeInterval? {
        guard let p = active(now) else { return AdaptiveSchedule.legacyUploadDelay }
        if p.batches { return nil }
        let span = p.uploadDebounceMax - p.uploadDebounceMin
        return p.uploadDebounceMin + (span <= 0 ? 0 : random * span)
    }

    /// Time between foreground heartbeats.
    public func heartbeatInterval(_ now: Date) -> TimeInterval {
        if supported == false { return notFound ? AdaptiveSchedule.unsupportedProbe : AdaptiveSchedule.disabledProbe }
        if let h = active(now)?.heartbeatInterval, h > 0 { return h }
        return AdaptiveSchedule.defaultHeartbeat
    }

    /// The event stream is wanted: the policy says `channel: events` and the server offers it.
    public func wantsEvents(_ now: Date) -> Bool {
        active(now)?.eventsChannel == true && capabilities.events && now >= eventsBlockedUntil
    }

    /// The stream was refused (429 limit, 404 unavailable): rely on the heartbeat until then.
    public mutating func blockEvents(until: Date) {
        if until > eventsBlockedUntil { eventsBlockedUntil = until }
    }

    /// This device's time corrected by the observed server offset (used to stamp local edits).
    public func corrected(_ localNow: Date) -> Date { localNow.addingTimeInterval(clockOffset) }

    /// Forget everything learnt from the server (sign-out, pause).
    public mutating func reset() {
        supported = nil
        notFound = false
        policy = nil
        serverPreference = nil
        capabilities = .none
        boostUntil = nil
        lastHeartbeat = nil
        eventsBlockedUntil = .distantPast
    }
}
