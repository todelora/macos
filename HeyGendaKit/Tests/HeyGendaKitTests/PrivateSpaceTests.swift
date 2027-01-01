import Foundation
import Testing
@testable import HeyGendaKit

/// The fake cloud plus POST /v1/private-spaces/claim (backend ADR 0011): a pending assignment provisions the Space's tag
/// and configuration in the personal space; later claims answer the same Space, `new: false`.
final class ClaimCloud: HTTPTransport, @unchecked Sendable {
    let base: FakeCloud
    var pending = true
    var refuse: (status: Int, code: String)?
    private(set) var claims: [String?] = []
    private(set) var calls: [String] = []
    let lock = NSLock()
    static let configId = "spp_" + String(repeating: "a1", count: 16)
    static let tagId = "tag-private-1"

    init(_ base: FakeCloud) { self.base = base }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let path = request.url!.path
        lock.withLock { calls.append((request.httpMethod ?? "") + " " + path) }
        guard request.httpMethod == "POST", path == "/v1/private-spaces/claim" else { return try await base.send(request) }
        let answer: (Int, JSONObject) = lock.withLock {
            claims.append(request.value(forHTTPHeaderField: "X-Tenant-ID"))
            if let refuse { return (refuse.status, ["error": ["code": .string(refuse.code), "message": "no", "request_id": "r"]]) }
            let created = pending
            if pending {
                pending = false
                base.remoteWrite("tag", Tag(id: ClaimCloud.tagId, name: "Todelora", now: Date(timeIntervalSince1970: 1_800_000_000)).json)
                base.remoteWrite("space_config", ["id": .string(ClaimCloud.configId), "template": "todelora", "kind": "private", "name": "Todelora",
                                                  "tagId": .string(ClaimCloud.tagId), "categories": [], "state": "active", "pinned": true, "position": 0,
                                                  "showProgress": false, "createdUtc": "2027-01-01T00:00:00Z", "modifiedUtc": "2027-01-01T00:00:00Z"])
            }
            return (200, ["private_spaces": [["space_config_id": .string(ClaimCloud.configId), "display_name": "Todelora", "template": "todelora", "new": .bool(created)]]])
        }
        return (JSONValue.object(answer.1).data(), HTTPURLResponse(url: request.url!, statusCode: answer.0, httpVersion: nil, headerFields: nil)!)
    }
}

func claimDevice(_ cloud: ClaimCloud) throws -> (Workspace, SyncEngine) {
    let ws = try memoryWorkspace()
    let secrets = MemorySecrets()
    let api = APIClient(baseURLs: [URL(string: "http://127.0.0.1:9")!], secrets: secrets, transport: cloud, platform: "macos")
    secrets.set("a1r_test", for: "refresh_token")
    api.session = SessionInfo(userId: "u1", email: "test@example.invalid", tenantId: nil, tenantName: nil, syncEnabled: false, deviceId: nil)
    return (ws, SyncEngine(workspace: ws, api: api))
}

@Suite("Private Spaces (BL-094)", .serialized)
struct PrivateSpaceTests {
    @Test func theClaimRunsAfterThePushAndBeforeThePullOncePerStart() async throws {
        let cloud = ClaimCloud(FakeCloud())
        let (ws, sync) = try claimDevice(cloud)
        _ = try ws.addTask(title: "Something to push")
        _ = await sync.enable(tenantId: "personal-1") // the first sync run
        let run = cloud.calls
        let push = try #require(run.firstIndex(of: "POST /v1/sync/push"))
        let claim = try #require(run.firstIndex(of: "POST /v1/private-spaces/claim"))
        #expect(push < claim)
        #expect(run[claim...].contains { $0.hasPrefix("GET /v1/sync/changes") }, "the pull after the claim brings the Space")
        #expect(cloud.claims.allSatisfy { $0 == "personal-1" })
        // The Space the claim provisioned arrives with the same run's pull: named, pinned, private.
        let config = try #require(ws.spaceConfig(ClaimCloud.configId))
        #expect(SpaceRules.isPrivate(config) && SpaceRules.displayName(config) == "Todelora")
        #expect(ws.pinnedSpaces().map(\.id) == [ClaimCloud.configId])
        #expect(ws.privateSpaces().map(\.id) == [ClaimCloud.configId])
        #expect(await sync.claimedPrivateSpaces.first?.isNew == true)
        // Once per app start.
        let claims = cloud.claims.count
        _ = await sync.syncNow()
        #expect(cloud.claims.count == claims)
    }

    @Test func refusalsAreQuietAndNeverStopTheSync() async throws {
        for (status, code) in [(409, "PERSONAL_SPACE_REQUIRED"), (403, "ENTITLEMENT_REQUIRED"), (403, "FORBIDDEN"), (404, "NOT_FOUND")] {
            let cloud = ClaimCloud(FakeCloud())
            cloud.refuse = (status, code)
            let (ws, sync) = try claimDevice(cloud)
            _ = await sync.enable(tenantId: "s")
            let status1 = await sync.syncNow()
            #expect(status1.state == .synced, "\(code)")
            #expect(ws.store.syncIssues().isEmpty)
            _ = await sync.syncNow()
            #expect(cloud.claims.count == 1, "\(code): not asked again in this run of the app")
        }
        // A server error is tried again at the next sync.
        let cloud = ClaimCloud(FakeCloud())
        cloud.refuse = (503, "UNAVAILABLE")
        let (_, sync) = try claimDevice(cloud)
        _ = await sync.enable(tenantId: "s")
        _ = await sync.syncNow()
        cloud.refuse = nil
        _ = await sync.syncNow()
        #expect(await sync.claimedPrivateSpaces.count == 1)
    }

    @Test func aPrivateSpaceIsNeverCreatedHereOrSentAsACreate() async throws {
        let ws = try memoryWorkspace()
        #expect(throws: SpaceError.self) { try ws.enableSpace("todelora") }
        #expect(!SpaceRules.templates.contains { $0.id == "todelora" })
        // A private record the cloud does not have stays on this device.
        let cloud = ClaimCloud(FakeCloud())
        cloud.refuse = (404, "NOT_FOUND")
        let (device, sync) = try claimDevice(cloud)
        let local = SpaceConfig(json: ["id": "spp_00000000000000000000000000000001", "template": "todelora", "kind": "private", "tagId": "t",
                                       "state": "active", "pinned": true, "position": 0, "createdUtc": "2027-01-01T00:00:00Z"])
        try device.store.write { try Store.put(.spaceConfig, local.json, in: $0, record: false) }
        _ = await sync.enable(tenantId: "s")
        try device.renameSpace(local.id, "Mine")
        _ = await sync.syncNow()
        let sent = cloud.base.pushes.flatMap { $0 }.filter { $0.string("resource_type") == "space_config" }
        #expect(sent.isEmpty)
        #expect(cloud.base.records["space_config/\(local.id)"] == nil)
    }

    @Test func theOwnerRenamesArchivesRestoresAndExportsWithoutChangingIdentity() async throws {
        let cloud = ClaimCloud(FakeCloud())
        let (ws, sync) = try claimDevice(cloud)
        _ = await sync.enable(tenantId: "s")
        _ = await sync.syncNow()
        let id = ClaimCloud.configId
        let t = try ws.addTask(toSpace: id, title: "Launch checklist", categoryKey: "production_readiness")
        try ws.renameSpace(id, "Company")
        try ws.disableSpace(id)
        #expect(ws.pinnedSpaces().isEmpty)
        #expect(ws.privateSpaces().map(\.id) == [id]) // archived, still listed
        try ws.restoreSpace(id)
        _ = await sync.syncNow()
        let patches = cloud.base.pushes.flatMap { $0 }.filter { $0.string("resource_type") == "space_config" }
        #expect(patches.allSatisfy { $0.string("action") == "patch" })
        for p in patches {
            let changes = p.object("changes") ?? [:]
            #expect(changes["template"] == nil && changes["kind"] == nil && changes["tagId"] == nil)
        }
        let server = try #require(cloud.base.records["space_config/\(id)"]?.obj)
        #expect(server.string("name") == "Company" && server.string("kind") == "private" && server.string("tagId") == ClaimCloud.tagId)
        // Its tasks are ordinary tasks, sensitive like Health.
        #expect(ws.task(t.id)?.listId == ws.defaultListForNewTasks().id)
        #expect(ws.isSensitiveTask(t.id))
        #expect(ws.exportSpace(id).array("tasks")?.count == 1)
        ws.deleteSpace(id)
        _ = await sync.syncNow()
        #expect(cloud.base.records["space_config/\(id)"]?.deleted == true)
        #expect(ws.task(t.id) != nil)
    }

    @Test func aPrivateSpaceOfAnUnknownTemplateIsReadOnlyButListedAndDeletable() throws {
        let ws = try memoryWorkspace()
        let later = SpaceConfig(json: ["id": "spp_00000000000000000000000000000002", "template": "atelier", "tagId": "t", "state": "active",
                                       "pinned": true, "position": 0, "createdUtc": "2027-01-01T00:00:00Z"])
        try ws.store.write { try Store.put(.spaceConfig, later.json, in: $0, record: false) }
        #expect(SpaceRules.isPrivate(later)) // by its id, even without the kind
        #expect(SpaceRules.templateFor(later) == nil)
        #expect(ws.pinnedSpaces().map(\.id) == [later.id])
        #expect(throws: SpaceError.self) { try ws.renameSpace(later.id, "Other") }
        #expect(SpaceRules.isSensitive(later))
        // A free record never borrows a private template.
        let free = SpaceConfig(json: ["id": "sp_todelora", "template": "todelora", "kind": "free", "tagId": "t2", "state": "active"])
        #expect(SpaceRules.templateFor(free) == nil)
        ws.deleteSpace(later.id)
        #expect(ws.privateSpaces().isEmpty)
    }
}
