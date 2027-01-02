import Foundation
import Testing
@testable import HeyGendaKit

/// The fake cloud with the Free limits of backend PLAN-LIM-01 (D-048): new tasks over the count are rejected with
/// `LIMIT_REACHED`, note pictures over the storage answer `507 STORAGE_QUOTA_EXCEEDED`, and the whole push can answer 507.
final class LimitCloud: HTTPTransport, @unchecked Sendable {
    let base: FakeCloud
    var tasksFull = false
    var storageFull = false
    var pushFull = false
    private(set) var pictureUploads = 0
    private(set) var pushes = 0
    let lock = NSLock()
    init(_ base: FakeCloud) { self.base = base }

    private func reply(_ req: URLRequest, _ status: Int, _ body: JSONObject) -> (Data, HTTPURLResponse) {
        (JSONValue.object(body).data(), HTTPURLResponse(url: req.url!, statusCode: status, httpVersion: nil, headerFields: nil)!)
    }

    private static let quota: JSONObject = ["error": ["code": "STORAGE_QUOTA_EXCEEDED", "message": "Your cloud storage is full (50 MB on Free).",
                                                      "limit": "hosted_bytes", "limit_value": 50_000_000, "plan": "free", "request_id": "r"]]

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url!.path
        if request.httpMethod == "PUT", path.hasPrefix("/v1/note-assets/") {
            let full: Bool = lock.withLock { pictureUploads += 1; return storageFull }
            return full ? reply(request, 507, LimitCloud.quota) : reply(request, 201, [:])
        }
        if request.httpMethod == "POST", path == "/v1/sync/push" {
            let (whole, tasks): (Bool, Bool) = lock.withLock { pushes += 1; return (pushFull, tasksFull) }
            if whole { return reply(request, 507, LimitCloud.quota) }
            if tasks {
                let body = try JSONValue.parse(request.httpBody!).object!
                let mutations = body.array("mutations")!.compactMap(\.object)
                if mutations.contains(where: { $0.string("resource_type") == "task" && $0.string("action") == "create" }) {
                    // Each task create is refused, the rest goes through the fake cloud as usual.
                    let results: [JSONValue] = try await mutations.asyncMap { m in
                        if m.string("resource_type") == "task", m.string("action") == "create" {
                            return .object(["mutation_id": m["mutation_id"]!, "status": "rejected", "code": "LIMIT_REACHED",
                                            "message": "Free includes up to 10,000 tasks in the cloud."])
                        }
                        var one = request
                        one.httpBody = JSONValue.object(["mutations": [.object(m)]]).data()
                        let (data, _) = try await base.send(one)
                        return try JSONValue.parse(data).object!.array("results")![0]
                    }
                    return reply(request, 200, ["results": .array(results)])
                }
            }
        }
        return try await base.send(request)
    }
}

private extension Array {
    func asyncMap<T>(_ f: (Element) async throws -> T) async rethrows -> [T] {
        var out: [T] = []
        for e in self { out.append(try await f(e)) }
        return out
    }
}

/// `directory`: a store on disk, for files (pictures are kept next to the database, not in memory).
private func limitedDevice(_ cloud: LimitCloud, directory: URL? = nil) -> (Workspace, SyncEngine) {
    let ws: Workspace
    if let directory {
        let store = try! Store(directory: directory)
        store.postsChanges = false
        ws = Workspace(store: store, now: { Instant.parse("2026-11-21T10:00:00Z")! }, zone: TimeZone(identifier: "Europe/Berlin")!)
    } else {
        ws = try! memoryWorkspace()
    }
    let secrets = MemorySecrets()
    let api = APIClient(baseURLs: [URL(string: "http://127.0.0.1:9")!], secrets: secrets, transport: cloud, platform: "macos")
    secrets.set("a1r_test", for: "refresh_token")
    api.session = SessionInfo(userId: "u1", email: "test@example.invalid", tenantId: nil, tenantName: nil, syncEnabled: false, deviceId: nil)
    return (ws, SyncEngine(workspace: ws, api: api))
}

@Suite("Free plan limits (D-048, PLAN-LIM-01)", .serialized)
struct FreeLimitsTests {
    @Test func theLimitsAndUsageOfTheEntitlementsAreRead() throws {
        let free: JSONObject = ["plan": "free",
                                "limits": ["hosted_tasks": 10_000, "cloud_bytes": 50_000_000],
                                "usage": ["hosted_tasks": 9_500, "cloud_bytes": 12_000_000, "record_bytes": 2_000_000]]
        let limits = try #require(CloudLimits.parse(free))
        #expect(limits.tasks == CloudLimits.Meter(used: 9_500, limit: 10_000))
        #expect(limits.storage?.limit == 50_000_000)
        #expect(limits.recordBytes == 2_000_000)
        #expect(limits.tasks?.nearly == true)
        #expect(limits.storage?.nearly == false)
        #expect(limits.nearly && !limits.reached)
        #expect(abs((limits.storage?.fraction ?? 0) - 0.24) < 0.0001)

        var full = free
        full["usage"] = ["hosted_tasks": 10_000, "cloud_bytes": 60_000_000]
        let reached = try #require(CloudLimits.parse(full))
        #expect(reached.reached && !reached.nearly)
        #expect(reached.storage?.fraction == 1)
        #expect(reached.note.contains("stay on this device"))

        // Paid plans: limits are null, nothing to show; servers from before the limits have no usage keys either.
        #expect(CloudLimits.parse(["plan": "personal", "limits": ["hosted_tasks": .null, "cloud_bytes": .null], "usage": ["hosted_tasks": 3]]) == nil)
        #expect(CloudLimits.parse(["plan": "free", "limits": [:]]) == nil)
        #expect(CloudLimits.parse(nil) == nil)
    }

    @Test func aTaskOverTheLimitStaysLocalWithTheServersMessageAndIsNotSentAgain() async throws {
        let cloud = LimitCloud(FakeCloud())
        let (ws, sync) = limitedDevice(cloud)
        await sync.enable(tenantId: "s")
        cloud.tasksFull = true
        let t = try ws.addTask(title: "One too many")
        let status = await sync.syncNow()
        #expect(status.state == .synced)
        #expect(ws.task(t.id) != nil, "kept on this device")
        #expect(cloud.base.records["task/\(t.id)"] == nil)
        #expect(ws.store.outbox().isEmpty, "no retry loop")
        let issue = try #require(ws.store.syncIssues().first { $0.objectId == t.id })
        #expect(issue.message.contains("Free includes up to 10,000 tasks in the cloud."))

        let pushes = cloud.pushes
        await sync.syncNow()
        #expect(cloud.pushes == pushes, "nothing is pushed again until the task changes")
    }

    @Test func aPictureOverTheStorageStaysLocalAndIsNotUploadedAgain() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("a1-limits-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let cloud = LimitCloud(FakeCloud())
        let (ws, sync) = limitedDevice(cloud, directory: dir)
        await sync.enable(tenantId: "s")
        cloud.storageFull = true
        let picture = Data([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A] + Array(repeating: UInt8(9), count: 64))
        let sha = try ws.storeBlob(.notePicture, picture, mime: "image/png")
        var note = ws.addNote(title: "Receipt")
        note.assets = [sha]
        ws.save(note)

        let status = await sync.syncNow()
        #expect(status.state == .synced, "a full storage does not stop the rest of the sync")
        #expect(cloud.pictureUploads == 1)
        #expect(ws.blobData(.notePicture, sha) == picture, "the picture stays on this device")
        #expect(cloud.base.records["note/\(note.id)"] != nil, "the note itself still syncs")
        let issue = try #require(ws.store.syncIssues().first { $0.objectId == note.id })
        #expect(issue.message.contains("Your cloud storage is full (50 MB on Free)."))

        var copy = ws.addNote(title: "Receipt, again")
        copy.assets = [sha]
        ws.save(copy)
        await sync.syncNow()
        #expect(cloud.pictureUploads == 1, "a refused picture is not sent again")
        #expect(cloud.base.records["note/\(copy.id)"] != nil)
    }

    @Test func aWholePushOverTheStorageShowsTheServersMessageNotABusyCloud() async throws {
        let cloud = LimitCloud(FakeCloud())
        let (ws, sync) = limitedDevice(cloud)
        await sync.enable(tenantId: "s")
        cloud.pushFull = true
        let t = try ws.addTask(title: "Big")
        let status = await sync.syncNow()
        #expect(status.state == .errorPermanent)
        #expect(status.message?.contains("Your cloud storage is full (50 MB on Free).") == true)
        #expect(status.message?.contains("stay on this device") == true)
        #expect(ws.task(t.id) != nil)
        #expect(SyncEngine.retryLater(APIError(status: 507, code: "STORAGE_QUOTA_EXCEEDED", message: "full", body: nil)) == false)
        #expect(SyncEngine.retryLater(APIError(status: 503, code: nil, message: "busy", body: nil)) == true)
    }
}
