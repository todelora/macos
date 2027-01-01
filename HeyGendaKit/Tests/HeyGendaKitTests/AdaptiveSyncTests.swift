import Foundation
import Testing
@testable import HeyGendaKit

/// The fake cloud with adaptive sync (BL-098): a heartbeat with a scripted answer, and pushes with
/// `conflict_policy: auto` merged by the server (no version conflict), optionally answering a `sync_hint`.
final class AdaptiveCloud: HTTPTransport, @unchecked Sendable {
    let base: FakeCloud
    let lock = NSLock()
    /// The heartbeat answer; nil answers 404 (an older server).
    var heartbeat: JSONObject?
    var heartbeatStatus = 200
    var heartbeats: [JSONObject] = []
    var autoMutations: [JSONObject] = []
    /// Answered by the next automatic push.
    var resolution: String?
    var hint: JSONObject?
    var preference: (data: JSONObject, version: Int64)?
    var preferenceWrites: [(body: JSONObject, ifMatch: String?)] = []
    init(_ base: FakeCloud) { self.base = base }

    private func reply(_ req: URLRequest, _ status: Int, _ body: JSONObject) -> (Data, HTTPURLResponse) {
        (JSONValue.object(body).data(), HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url!.path
        let body = request.httpBody.flatMap { try? JSONValue.parse($0) }?.object
        if path == "/v1/sync/heartbeat" {
            return lock.withLock {
                heartbeats.append(body ?? [:])
                guard let heartbeat else { return reply(request, 404, ["error": ["code": "NOT_FOUND", "message": "nope", "request_id": "r"]]) }
                return heartbeatStatus == 200 ? reply(request, 200, heartbeat)
                    : reply(request, heartbeatStatus, ["error": ["code": "RATE_LIMITED", "message": "slow", "request_id": "r", "retry_after_seconds": 90]])
            }
        }
        if path == AdaptiveSyncClient.preferencePath {
            return lock.withLock {
                if request.httpMethod == "PUT" {
                    preferenceWrites.append((body ?? [:], request.value(forHTTPHeaderField: "If-Match")))
                    let current = preference?.version ?? 0
                    if request.value(forHTTPHeaderField: "If-Match") != "\"\(current)\"" {
                        return reply(request, 409, ["error": ["code": "VERSION_CONFLICT", "message": "stale", "request_id": "r"]])
                    }
                    preference = (body?.object("data") ?? [:], current + 1)
                    return reply(request, 200, ["data": .object(preference!.data), "version": .int(current + 1)])
                }
                return reply(request, 200, ["data": .object(preference?.data ?? [:]), "version": .int(preference?.version ?? 0)])
            }
        }
        if path == "/v1/sync/push", let mutations = body?.array("mutations")?.compactMap(\.object),
           mutations.contains(where: { $0.string("conflict_policy") == "auto" }) {
            return lock.withLock {
                base.pushes.append(mutations)
                var results: [JSONValue] = []
                for m in mutations {
                    autoMutations.append(m)
                    let id = m.string("resource_id")!, key = "task/" + id
                    var result: JSONObject = ["mutation_id": m["mutation_id"]!, "status": "applied"]
                    if resolution == "deleted" {
                        result["resolution"] = "deleted"
                        results.append(.object(result)); continue
                    }
                    switch m.string("action") {
                    case "create": base.remoteWrite("task", m.object("resource")!)
                    case "patch":
                        var obj = base.records[key]!.obj
                        for (k, v) in m.object("changes")! { if v.isNull { obj.removeValue(forKey: k) } else { obj[k] = v } }
                        if resolution == "merged" { obj["notes"] = "merged on the server" }
                        base.remoteWrite("task", obj) // never a version conflict: the server merged it
                    default: break
                    }
                    if let resolution { result["resolution"] = .string(resolution) }
                    let r = base.records[key]!
                    result["record"] = ["id": .string(id), "version": .int(r.version), "task": .object(r.obj)]
                    results.append(.object(result))
                }
                var answer: JSONObject = ["results": .array(results)]
                if let hint { answer["sync_hint"] = .object(hint) }
                return reply(request, 200, answer)
            }
        }
        return try await base.send(request)
    }
}

/// A clock the tests move by hand.
final class TestClock: @unchecked Sendable {
    var now: Date
    init(_ now: Date = Instant.parse("2027-01-02T10:00:00Z")!) { self.now = now }
    func advance(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }
}

func policyJSON(state: String = "multi_device", sync: Int = 900, heartbeat: Int = 300, debounce: (Int, Int) = (2000, 4000),
                channel: String = "events", expires: String = "2027-01-02T11:00:00Z") -> JSONObject {
    ["state": .string(state), "sync_interval_seconds": .int(Int64(sync)), "heartbeat_interval_seconds": .int(Int64(heartbeat)),
     "upload_debounce_min_ms": .int(Int64(debounce.0)), "upload_debounce_max_ms": .int(Int64(debounce.1)), "channel": .string(channel),
     "conflict_interval_seconds": 30, "conflict_boost_seconds": 600, "expires_at": .string(expires)]
}

func heartbeatJSON(policy: JSONObject = policyJSON(), adaptive: Bool = true, autoResolve: Bool = true, events: Bool = true,
                   pending: Bool = false, serverTime: String = "2027-01-02T10:00:00Z") -> JSONObject {
    ["server_time": .string(serverTime), "capabilities": ["adaptive": .bool(adaptive), "auto_resolve": .bool(autoResolve), "events": .bool(events)],
     "preference": ["mode": "adaptive", "interval_minutes": 15], "policy": .object(policy), "foreground_devices": 2, "changes_pending": .bool(pending)]
}

@Suite("Adaptive sync: policy and schedule (BL-098)")
struct AdaptiveScheduleTests {
    let t0 = Instant.parse("2027-01-02T10:00:00Z")!

    @Test func parsesThePolicyAndFallsBackWhenItExpires() throws {
        let hb = try #require(HeartbeatResult.parse(heartbeatJSON(policy: policyJSON(expires: "2027-01-02T10:12:00Z"))))
        #expect(hb.capabilities == SyncCapabilities(adaptive: true, autoResolve: true, events: true))
        #expect(hb.changesPending == false)
        var s = AdaptiveSchedule(legacyInterval: 300)
        #expect(s.syncInterval(t0) == 300)
        #expect(s.uploadDelay(t0) == AdaptiveSchedule.legacyUploadDelay)
        s.apply(hb, sentAt: t0, receivedAt: t0)
        #expect(s.supported == true)
        #expect(s.syncInterval(t0) == 900)
        let delay = try #require(s.uploadDelay(t0, random: 0.5))
        #expect(abs(delay - 3) < 0.001)
        #expect(s.wantsEvents(t0))
        #expect(s.heartbeatInterval(t0) == 300)
        // after expires_at the existing schedule applies again
        let later = t0.addingTimeInterval(13 * 60)
        #expect(s.active(later) == nil)
        #expect(s.syncInterval(later) == 300)
        #expect(!s.wantsEvents(later))
    }

    @Test func singleDeviceBatchesUploadsUntilTheNextSync() throws {
        var s = AdaptiveSchedule(legacyInterval: 300)
        s.apply(try #require(HeartbeatResult.parse(heartbeatJSON(policy: policyJSON(state: "single_device", debounce: (0, 0), channel: "none")))),
                sentAt: t0, receivedAt: t0)
        #expect(s.uploadDelay(t0) == nil)
        #expect(!s.wantsEvents(t0))
    }

    @Test func olderServerAndSwitchedOffKeepTheExistingSchedule() throws {
        var s = AdaptiveSchedule(legacyInterval: 300)
        s.unsupported(t0)
        #expect(s.supported == false)
        #expect(s.heartbeatInterval(t0) == AdaptiveSchedule.unsupportedProbe)
        #expect(s.syncInterval(t0) == 300)
        s.apply(try #require(HeartbeatResult.parse(heartbeatJSON(adaptive: false))), sentAt: t0, receivedAt: t0)
        #expect(s.policy == nil)
        #expect(s.heartbeatInterval(t0) == AdaptiveSchedule.disabledProbe)
    }

    @Test func clockOffsetCorrectsTheExpiry() throws {
        var s = AdaptiveSchedule(legacyInterval: 300)
        // The server is 2 minutes ahead of this device.
        s.apply(try #require(HeartbeatResult.parse(heartbeatJSON(policy: policyJSON(expires: "2027-01-02T10:12:00Z"), serverTime: "2027-01-02T10:02:00Z"))), sentAt: t0, receivedAt: t0)
        #expect(abs(s.clockOffset - 120) < 0.001)
        #expect(s.active(t0.addingTimeInterval(9 * 60 + 30)) != nil)
        #expect(s.active(t0.addingTimeInterval(10 * 60 + 30)) == nil) // expires 10:12 server time = 10:10 here
    }

    @Test func aHintBoostsForABoundedTime() throws {
        var s = AdaptiveSchedule(legacyInterval: 300)
        let hint = try #require(SyncHint.parse(["pull_now": true, "interval_seconds": 2, "duration_seconds": 99_999]))
        #expect(hint.interval == 10) // never faster than 10 s
        #expect(hint.duration == 3600)
        s.boost(hint, t0)
        #expect(s.syncInterval(t0) == 10)
        #expect(s.syncInterval(t0.addingTimeInterval(3601)) == 300)
    }

    @Test func preferenceDefaultsAndRoundTrip() {
        #expect(SyncPreference.parse(nil) == .default)
        #expect(SyncPreference.parse(["mode": "Realtime", "intervalMinutes": 7]) == SyncPreference(mode: .realtime, intervalMinutes: 15))
        #expect(SyncPreference.parse(SyncPreference(mode: .adaptive, intervalMinutes: 60).json).intervalMinutes == 60)
    }
}

@Suite("Adaptive sync: event stream parsing and backoff")
struct SSETests {
    @Test func parsesEventsCommentsAndRetry() {
        var p = SSEParser()
        var events: [SSEEvent] = []
        for line in [": keepalive", "retry: 10000", "event: ready", "data: {}", "", "", "event: changes", "data: {\"a\":1}", "data: x", "", "data: plain", ""] {
            if let e = p.feed(line) { events.append(e) }
        }
        #expect(events.map(\.type) == ["ready", "changes", "message"])
        #expect(events[1].data == "{\"a\":1}\nx")
        #expect(p.retry == 10)
    }

    @Test func backoffGrowsWithJitterAndIsCapped() {
        var b = ReconnectBackoff()
        #expect(b.next(random: 1) == 10)
        #expect(b.next(random: 1) == 20)
        #expect(b.next(random: 0) == 20) // half of 40
        for _ in 0..<20 { _ = b.next(random: 1) }
        #expect(b.next(random: 1) == ReconnectBackoff.cap)
        b.reset()
        #expect(b.next(random: 1) == 10)
    }
}

@Suite("Adaptive sync: edit times and automatic task conflicts", .serialized)
struct AutoResolveTests {
    @Test func changedKeysNameFieldsAndItems() {
        let before: JSONObject = ["id": "t", "title": "A", "modifiedUtc": "x", "subtasks": [["id": "s1", "title": "one"], ["id": "s2", "title": "two"]],
                                  "reminders": [["id": "r1", "at": "2027-01-03T09:00:00Z", "dismissed": false]]]
        var after = before
        after["title"] = "B"
        after["modifiedUtc"] = "y"
        after["subtasks"] = [["id": "s1", "title": "one!"], ["id": "s3", "title": "three"]]
        after["reminders"] = [["id": "r1", "at": "2027-01-03T09:00:00Z", "dismissed": true]] // device state only
        #expect(Set(TaskEditClocks.changedKeys(before: before, after: after)) == ["title", "subtasks/s1", "subtasks/s2", "subtasks/s3", "*"])
        #expect(TaskEditClocks.changedKeys(before: nil, after: after) == ["*"])
        var same = before
        same["modifiedUtc"] = "z"
        same["notes"] = .array([])
        #expect(TaskEditClocks.changedKeys(before: before, after: same).isEmpty)
    }

    @Test func autoDiffSendsOnlyWhatChanged() throws {
        let remote: JSONObject = ["id": "t", "title": "A", "notes": "n", "important": false, "subtasks": [["id": "s1", "title": "one"]], "modifiedUtc": "1"]
        var local = remote
        local["important"] = true
        local["modifiedUtc"] = "2"
        local.removeValue(forKey: "notes")
        let patch = try #require(TaskEditClocks.autoDiff(remote: remote, local: local))
        #expect(Set(patch.keys) == ["id", "important", "notes", "modifiedUtc"])
        #expect(patch["notes"] == .null)
        var moved = remote
        moved["subtasks"] = [["id": "s1", "title": "one"], ["id": "s2", "title": "two"]]
        #expect(TaskEditClocks.autoDiff(remote: remote, local: moved)?["subtasks"] == moved["subtasks"]) // the whole array
        var touched = remote
        touched["modifiedUtc"] = "3"
        #expect(TaskEditClocks.autoDiff(remote: remote, local: touched) == nil)
    }

    @Test func editsAreStampedAndSentWithTheirTimesThenForgotten() async throws {
        let (ws, engine, cloud) = try adaptiveDevice()
        await engine.enable(tenantId: "s")
        var t = try ws.addTask(title: "Plan trip")
        await engine.syncNow()
        await engine.setAutoResolve(true)
        t = ws.task(t.id)!
        t.title = "Plan the trip"
        t.subtasks = [Subtask(id: "s1", title: "Book")]
        ws.save(t)
        let stamps = try ws.store.read { try TaskEditClocks.stamps(t.id, in: $0) }
        #expect(Set(stamps.keys) == ["title", "subtasks/s1", "*"])
        cloud.resolution = "merged"
        await engine.syncNow()
        let m = try #require(cloud.autoMutations.last)
        #expect(m.string("conflict_policy") == "auto")
        #expect(m.string("edited_at") != nil)
        let fields = try #require(m.object("field_edited_at"))
        #expect(Set(fields.keys) == ["title", "subtasks/s1"])
        #expect(m.object("changes")?["important"] == nil) // unchanged fields never go
        // the merged record is this device's copy now; no conflict copy, no issue; stamps forgotten
        #expect(ws.task(t.id)?.notes == "merged on the server")
        #expect(ws.tasks().count == 1)
        #expect(ws.store.syncIssues().isEmpty)
        #expect(try ws.store.read { try TaskEditClocks.stamps(t.id, in: $0) }.isEmpty)
        #expect(ws.store.outbox().isEmpty)
    }

    @Test func aResolvedDeleteDeletesHere() async throws {
        let (ws, engine, cloud) = try adaptiveDevice()
        await engine.enable(tenantId: "s")
        var t = try ws.addTask(title: "Old idea")
        await engine.syncNow()
        await engine.setAutoResolve(true)
        t = ws.task(t.id)!
        t.title = "Old idea, edited"
        ws.save(t)
        cloud.resolution = "deleted"
        cloud.hint = ["pull_now": true, "interval_seconds": 30, "duration_seconds": 600]
        let hints = HintBox()
        await engine.setSyncHintHandler { hints.add($0) }
        let status = await engine.syncNow()
        #expect(status.state == .synced)
        #expect(ws.task(t.id) == nil)
        #expect(ws.store.outbox().isEmpty)
        #expect(hints.all.count == 1)
    }

    @Test func withoutAutoResolveConflictsStayAsBefore() async throws {
        let cloud = FakeCloud()
        let (ws, sync, _) = try signedInDevice(cloud)
        await sync.enable(tenantId: "s")
        var t = try ws.addTask(title: "Shared")
        await sync.syncNow()
        var remote = cloud.records["task/\(t.id)"]!.obj
        remote["title"] = "Shared (other device)"
        cloud.remoteWrite("task", remote)
        t = ws.task(t.id)!
        t.title = "Shared (this device)"
        ws.save(t)
        await sync.syncNow()
        #expect(cloud.pushes.flatMap { $0 }.allSatisfy { $0["conflict_policy"] == nil })
        #expect(ws.tasks().count == 2) // the conflict copy
    }
}

/// A signed-in device whose engine talks to the adaptive fake cloud.
func adaptiveDevice() throws -> (Workspace, SyncEngine, AdaptiveCloud) {
    let cloud = AdaptiveCloud(FakeCloud())
    let ws = try memoryWorkspace()
    let secrets = MemorySecrets()
    secrets.set("a1r_test", for: "refresh_token")
    let client = APIClient(baseURLs: [URL(string: "http://127.0.0.1:9")!], secrets: secrets, transport: cloud, platform: "macos")
    client.session = SessionInfo(userId: "u1", email: "test@example.invalid", tenantId: nil, tenantName: nil, syncEnabled: false, deviceId: nil)
    return (ws, SyncEngine(workspace: ws, api: client), cloud)
}

final class HintBox: @unchecked Sendable {
    private let lock = NSLock()
    private var hints: [SyncHint] = []
    func add(_ h: SyncHint) { lock.withLock { hints.append(h) } }
    var all: [SyncHint] { lock.withLock { hints } }
}

@Suite("Adaptive sync: the schedule driver", .serialized)
@MainActor
struct AdaptiveDriverTests {
    func device(_ heartbeat: JSONObject?) async throws -> (AdaptiveSyncDriver, AdaptiveCloud, TestClock, Workspace, Counter) {
        let base = FakeCloud()
        let cloud = AdaptiveCloud(base)
        cloud.heartbeat = heartbeat
        let ws = try memoryWorkspace()
        let secrets = MemorySecrets()
        secrets.set("a1r_test", for: "refresh_token")
        let client = APIClient(baseURLs: [URL(string: "http://127.0.0.1:9")!], secrets: secrets, transport: cloud, platform: "macos")
        client.session = SessionInfo(userId: "u1", email: "test@example.invalid", tenantId: nil, tenantName: nil, syncEnabled: false, deviceId: nil)
        let engine = SyncEngine(workspace: ws, api: client)
        await engine.enable(tenantId: "s")
        let clock = TestClock()
        let runs = Counter()
        let driver = AdaptiveSyncDriver(engine: engine, api: client, platform: "macos", now: { clock.now }) {
            runs.value += 1
            await engine.syncNow()
        }
        driver.random = { 0.5 }
        return (driver, cloud, clock, ws, runs)
    }

    @Test func startSendsAHeartbeatAndSyncsThenFollowsThePolicy() async throws {
        let (driver, cloud, clock, _, runs) = try await device(heartbeatJSON(policy: policyJSON(state: "single_device", sync: 900, debounce: (0, 0), channel: "none")))
        driver.start(loop: false)
        await driver.tick()
        #expect(cloud.heartbeats.count == 1)
        #expect(cloud.heartbeats[0].string("state") == "foreground")
        #expect(cloud.heartbeats[0].string("instance")?.hasPrefix("mac-") == true)
        #expect(runs.value == 1)
        #expect(await driver.engine.autoResolve)
        // batching: a local change waits for the regular sync
        driver.localChange()
        #expect(driver.nextUpload == nil)
        clock.advance(600)
        await driver.tick()
        #expect(runs.value == 1)
        clock.advance(301)
        await driver.tick()
        #expect(runs.value == 2)
        driver.stop()
    }

    @Test func severalDevicesUploadWithinSeconds() async throws {
        let (driver, _, clock, _, runs) = try await device(heartbeatJSON(policy: policyJSON(channel: "none")))
        driver.start(loop: false)
        await driver.tick()
        driver.localChange()
        let due = try #require(driver.nextUpload)
        #expect(abs(due.timeIntervalSince(clock.now) - 3) < 0.01)
        clock.advance(3.5)
        await driver.tick()
        #expect(runs.value == 2)
        #expect(driver.nextUpload == nil)
        driver.stop()
    }

    @Test func changesPendingAndEventsStartAPull() async throws {
        let (driver, cloud, clock, _, runs) = try await device(heartbeatJSON(policy: policyJSON(channel: "none")))
        driver.start(loop: false)
        await driver.tick()
        #expect(runs.value == 1)
        cloud.heartbeat = heartbeatJSON(policy: policyJSON(channel: "none"), pending: true)
        driver.refreshPolicy()
        await driver.tick()
        #expect(cloud.heartbeats.count == 2)
        #expect(runs.value == 2) // changes_pending started a pull in the same pass
        cloud.heartbeat = heartbeatJSON(policy: policyJSON(channel: "none"))
        driver.onEvent(SSEEvent(type: "changes"))
        #expect(driver.syncPending)
        driver.onEvent(SSEEvent(type: "policy"))
        #expect(driver.heartbeatPending)
        clock.advance(1)
        await driver.tick()
        #expect(cloud.heartbeats.count == 3)
        #expect(runs.value == 3)
        driver.stop()
    }

    @Test func anOlderServerKeepsTheExistingSchedule() async throws {
        let (driver, cloud, clock, _, runs) = try await device(nil)
        driver.start(loop: false)
        await driver.tick()
        #expect(driver.schedule.supported == false)
        #expect(await driver.engine.autoResolve == false)
        #expect(driver.nextHeartbeat.timeIntervalSince(clock.now) >= 3599)
        driver.localChange()
        #expect(driver.nextUpload.map { $0.timeIntervalSince(clock.now) } == AdaptiveSchedule.legacyUploadDelay)
        clock.advance(5)
        await driver.tick()
        #expect(runs.value == 2)
        #expect(cloud.heartbeats.count == 1)
        #expect(!driver.streamOpen) // the fake transport has no stream, and the server none either
        driver.stop()
    }

    @Test func rateLimitedHeartbeatWaitsForRetryAfter() async throws {
        let (driver, cloud, clock, _, _) = try await device(heartbeatJSON())
        cloud.heartbeatStatus = 429
        driver.start(loop: false)
        await driver.tick()
        #expect(abs(driver.nextHeartbeat.timeIntervalSince(clock.now) - 90) < 1)
        driver.stop()
    }

    @Test func backgroundAndBackAgain() async throws {
        let (driver, cloud, _, _, runs) = try await device(heartbeatJSON(policy: policyJSON(channel: "none")))
        driver.start(loop: false)
        await driver.tick()
        driver.backgrounded()
        #expect(!driver.foreground)
        await driver.closing(timeout: 1) // waits for the background heartbeat
        #expect(cloud.heartbeats.contains { $0.string("state") == "background" })
        driver.activated(restored: true)
        #expect(driver.syncPending && driver.heartbeatPending)
        await driver.tick()
        #expect(runs.value == 2)
        driver.stop()
    }

    @Test func preferenceIsSavedWithIfMatchAndNeverOverwritten() async throws {
        let (driver, cloud, _, _, _) = try await device(heartbeatJSON())
        let (pref, version) = try await driver.client.preference(tenant: "s")
        #expect(pref == .default && version == 0)
        try await driver.client.savePreference(tenant: "s", SyncPreference(mode: .realtime, intervalMinutes: 15), version: 0)
        #expect(cloud.preferenceWrites.last?.ifMatch == "\"0\"")
        #expect(cloud.preference?.data.string("mode") == "Realtime")
        await #expect(throws: APIError.self) {
            try await driver.client.savePreference(tenant: "s", SyncPreference(mode: .adaptive, intervalMinutes: 5), version: 0)
        }
        #expect(cloud.preference?.data.string("mode") == "Realtime") // a stale write changed nothing
    }
}

final class Counter: @unchecked Sendable {
    var value = 0
}
