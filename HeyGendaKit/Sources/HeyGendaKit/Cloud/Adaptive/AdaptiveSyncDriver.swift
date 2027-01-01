import Foundation

/// Background Cloud Sync schedule with adaptive sync (BL-098, backend ADR 0009): heartbeats while the app is in the
/// foreground, the server's policy (interval, upload debounce, event stream, conflict boost) until it expires, the event
/// stream when the policy says so, and the existing schedule whenever the server offers none of it. Runs on the main
/// actor; every sync goes through `sync` (the app model's run, so the status shown follows). Same rules as Windows
/// `AdaptiveSyncDriver`; the app shells report presence (activated, backgrounded, closing).
@MainActor
public final class AdaptiveSyncDriver {
    /// Longest an upload waits while edits keep coming (multi-device debounce).
    nonisolated public static let maxUploadWait: TimeInterval = 10
    /// The existing schedule's regular interval (no policy): a sync every 5 minutes, as on Windows.
    nonisolated public static let legacyInterval: TimeInterval = 300

    public private(set) var schedule: AdaptiveSchedule
    public let client: AdaptiveSyncClient
    public let events: SyncEventStream
    public private(set) var engine: SyncEngine
    private let sync: @MainActor () async -> Void
    private let now: () -> Date
    /// Jitter source (tests fix it).
    public var random: () -> Double = { Double.random(in: 0..<1) }
    /// Waits between stream reconnects (tests replace it).
    public var delay: (TimeInterval) async -> Void = { seconds in _ = try? await Task.sleep(nanoseconds: UInt64(max(0, seconds) * 1_000_000_000)) }

    public private(set) var foreground = true
    public private(set) var running = false
    public var streamOpen: Bool { stream != nil }

    private var backoff = ReconnectBackoff()
    private var loop: Task<Void, Never>?
    private var stream: Task<Void, Never>?
    private var streamGeneration = 0
    private var sleeper: Task<Void, Never>?
    private var heartbeatNow = false
    private var syncSoon = false
    private var lastSync: Date
    private var dueHeartbeat: Date = .distantPast
    private var dueUpload: Date?
    private var firstUpload: Date?
    private var uploadAsked: Date?
    private var firstReady = true

    public init(engine: SyncEngine, api: APIClient, platform: String, legacyInterval: TimeInterval = AdaptiveSyncDriver.legacyInterval,
                now: @escaping () -> Date = Date.init, sync: @escaping @MainActor () async -> Void) {
        self.engine = engine
        self.client = AdaptiveSyncClient(api: api, platform: platform)
        self.events = SyncEventStream(api: api)
        self.now = now
        self.sync = sync
        schedule = AdaptiveSchedule(legacyInterval: legacyInterval)
        lastSync = now()
        hookHints()
    }

    /// The app moved to another partition (a space switch, sign-in): the schedule follows its engine, from scratch.
    public func attach(_ engine: SyncEngine) {
        let wasRunning = running
        stop()
        self.engine = engine
        hookHints()
        if wasRunning { start() }
    }

    private func hookHints() {
        let e = engine
        Task { await e.setSyncHintHandler { hint in Task { @MainActor [weak self] in self?.boost(hint) } } }
    }

    /// A push answered `sync_hint`: sync faster for a while.
    public func boost(_ hint: SyncHint) { schedule.boost(hint, now()); wake() }

    /// Starts the schedule: a heartbeat and a sync at once. `loop` false only arms it (tests drive `tick()`).
    public func start(loop startLoop: Bool = true) {
        guard !running else { return }
        running = true
        heartbeatNow = true
        syncSoon = true
        guard startLoop else { return }
        loop = Task { [weak self] in
            guard let self else { return }
            await self.runLoop()
        }
    }

    /// Stops everything (pause, sign-out, another partition); forgets the server's policy.
    public func stop() {
        running = false
        loop?.cancel(); loop = nil
        wake()
        closeStream()
        schedule.reset()
        dueUpload = nil; firstUpload = nil; uploadAsked = nil
        let e = engine
        Task { await e.setAutoResolve(false) }
    }

    /// The app became active or came back: register as foreground; coming back from the background also syncs.
    public func activated(restored: Bool = false) {
        let t = now()
        let wasBackground = !foreground
        foreground = true
        if wasBackground || restored {
            heartbeatNow = true
            syncSoon = true
        } else if schedule.lastHeartbeat.map({ t.timeIntervalSince($0) >= 60 }) ?? true {
            heartbeatNow = true
        }
        wake()
    }

    /// The preference changed (or the server said so): ask for the effective policy now.
    public func refreshPolicy() { heartbeatNow = true; wake() }

    /// The app went to the background (hidden, minimized): best-effort flush and a background heartbeat; the stream closes.
    public func backgrounded() {
        guard foreground else { return }
        foreground = false
        closeStream()
        guard running else { return }
        Task { await backgroundHeartbeat() }
        if dueUpload != nil { syncSoon = true }
        wake()
    }

    /// The app is closing (or Cloud Sync pauses): background heartbeat, best effort within `timeout`.
    public func closing(timeout: TimeInterval = 2) async {
        let wasRunning = running
        foreground = false
        closeStream()
        guard wasRunning else { return }
        let beat = Task { await self.backgroundHeartbeat() }
        let limit = Task { try? await Task.sleep(nanoseconds: UInt64(timeout * 1_000_000_000)); beat.cancel() }
        await beat.value
        limit.cancel()
    }

    /// A local change was queued: upload after the policy's debounce, or with the next regular sync (batching).
    public func localChange() {
        let t = now()
        uploadAsked = t
        guard let delay = schedule.uploadDelay(t, random: random()) else { return }
        if firstUpload == nil { firstUpload = t }
        let due = t.addingTimeInterval(delay)
        let latest = firstUpload!.addingTimeInterval(AdaptiveSyncDriver.maxUploadWait)
        dueUpload = due > latest && latest > t ? latest : due
        wake()
    }

    /// A sync run that started at `startedAt` finished (from the schedule or the user).
    public func synced(startedAt: Date) {
        lastSync = now()
        if uploadAsked.map({ $0 <= startedAt }) ?? true { dueUpload = nil; firstUpload = nil; uploadAsked = nil }
    }

    /// When the next regular sync is due.
    public var nextSync: Date { lastSync.addingTimeInterval(schedule.syncInterval(now())) }
    public var nextUpload: Date? { dueUpload }
    public var nextHeartbeat: Date { dueHeartbeat }

    // MARK: - Loop

    private func wake() { sleeper?.cancel() }

    private func runLoop() async {
        while !Task.isCancelled && running {
            await tick()
            if Task.isCancelled || !running { return }
            let wait = min(max(nextWake().timeIntervalSince(now()), 0.2), 3600)
            let nap = Task { _ = try? await Task.sleep(nanoseconds: UInt64(wait * 1_000_000_000)) }
            sleeper = nap
            await nap.value
            sleeper = nil
        }
    }

    private func nextWake() -> Date {
        let t = now()
        if heartbeatNow || syncSoon { return t }
        var next = nextSync
        if foreground, dueHeartbeat < next { next = dueHeartbeat }
        if let upload = dueUpload, upload < next { next = upload }
        return next
    }

    /// One pass: heartbeat if due, sync if due, open or close the event stream. Public for tests.
    public func tick() async {
        if running && foreground && (heartbeatNow || now() >= dueHeartbeat) {
            heartbeatNow = false
            await heartbeat()
        }
        let t = now()
        if running && (syncSoon || t >= nextSync || (dueUpload.map { $0 <= t } ?? false)) {
            syncSoon = false
            let started = now()
            await sync()
            synced(startedAt: started)
        }
        updateStream()
    }

    private func heartbeat() async {
        let t = now()
        dueHeartbeat = t.addingTimeInterval(schedule.heartbeatInterval(t))
        guard let tenant = await engine.activeTenant() else { return }
        let cursor = await engine.cursor()
        let sent = now()
        let result: HeartbeatResult?
        do {
            result = try await client.heartbeat(tenant: tenant, foreground: true, cursor: cursor)
        } catch let e as APIError where e.code == "TENANT_NOT_FOUND" {
            await engine.accessRevoked()
            stop()
            return
        } catch let e as APIError {
            // Over the limit, offline or a server error: the current policy runs out by itself; try again later.
            let later = now()
            dueHeartbeat = later.addingTimeInterval(e.status == 429 ? (e.retryAfterSeconds ?? 60) : schedule.heartbeatInterval(later))
            return
        } catch {
            let later = now()
            dueHeartbeat = later.addingTimeInterval(schedule.heartbeatInterval(later))
            return
        }
        guard running else { return }
        let received = now()
        if let result { schedule.apply(result, sentAt: sent, receivedAt: received) } else { schedule.unsupported(received) }
        await engine.setAutoResolve(schedule.capabilities.autoResolve)
        await engine.setClockOffset(schedule.clockOffset)
        dueHeartbeat = received.addingTimeInterval(schedule.heartbeatInterval(received))
        if result?.changesPending == true { syncSoon = true }
    }

    private func backgroundHeartbeat() async {
        guard schedule.supported == true, let tenant = await engine.activeTenant() else { return }
        _ = try? await client.heartbeat(tenant: tenant, foreground: false, cursor: nil) // best effort: the lease ends by itself
    }

    // MARK: - Event stream

    private func updateStream() {
        let wanted = running && foreground && schedule.wantsEvents(now())
        if wanted && stream == nil {
            streamGeneration += 1
            let generation = streamGeneration
            stream = Task { [weak self] in
                guard let self else { return }
                await self.streamLoop(generation)
            }
        } else if !wanted && stream != nil {
            closeStream()
        }
    }

    private func closeStream() {
        stream?.cancel()
        stream = nil
    }

    private func streamLoop(_ generation: Int) async {
        defer { if streamGeneration == generation { stream = nil } }
        while !Task.isCancelled {
            guard let tenant = await engine.activeTenant() else { return }
            let opened = now()
            let end = await events.runOnce(tenant: tenant) { [weak self] ev in self?.onEvent(ev) }
            let t = now()
            if let hint = events.parser.retry { backoff.base = min(max(hint, 1), 60) }
            switch end {
            case .cancelled, .signedOut:
                return
            case .revoked:
                await engine.accessRevoked()
                stop()
                return
            case .unavailable:
                schedule.blockEvents(until: t.addingTimeInterval(1800)) // heartbeat only
                return
            case .limited:
                schedule.blockEvents(until: t.addingTimeInterval(max(events.retryAfter ?? 0, 600))) // changes_pending instead
                return
            case .ended where t.timeIntervalSince(opened) >= 60:
                backoff.reset()
            default:
                break
            }
            await delay(backoff.next(random: random()))
            if Task.isCancelled || !foreground || !schedule.wantsEvents(now()) { return }
        }
    }

    /// Handles one event (public for tests): pull on changes and after each reconnect, heartbeat on policy.
    public func onEvent(_ ev: SSEEvent) {
        switch ev.type {
        case "ready":
            // Notifications sent while disconnected are not replayed: pull once after every reconnect.
            if !firstReady || now().timeIntervalSince(lastSync) > 30 { syncSoon = true }
            firstReady = false
        case "changes":
            syncSoon = true
        case "policy":
            heartbeatNow = true
        default:
            break
        }
        wake()
    }

    /// Whether a sync is waiting to run at the next pass (tests).
    public var syncPending: Bool { syncSoon }
    public var heartbeatPending: Bool { heartbeatNow }
}
