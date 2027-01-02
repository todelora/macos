import Foundation
import Testing
import HeyGendaKit
@testable import HeyGendaUI

/// Cloud Sync on at email sign-in (BL-102, D-047, D-048; Windows #50): the Personal space is found or made, this device's
/// tasks join the account without a question and with a notice, signed out nothing syncs, Turn off stays off until
/// turned on or the next sign-in, a server refusing sync for the plan keeps everything local and is tried again, and
/// another account never gets the first one's data (MIG-09).
@MainActor
@Suite("Cloud Sync on at sign-in (BL-102)", .serialized)
struct CloudSyncOnTests {
    /// The notice names the device it runs on (`AppModel.syncOnNotice`): the kit tests also run on the iOS Simulator
    /// (todelora/ios CI job kit-tests).
    #if os(macOS)
    static let thisDevice = "this Mac"
    #else
    static let thisDevice = "this iPhone"
    #endif

    struct Device {
        let root: URL, prefs: UserDefaults, secrets: MemorySecrets
        var model: AppModel
    }

    static func device(_ cloud: AccountsCloud) -> Device {
        let root = AppModelHarness.folder(), prefs = AppModelHarness.prefs(), secrets = MemorySecrets()
        return Device(root: root, prefs: prefs, secrets: secrets,
                      model: AppModelHarness.model(root: root, prefs: prefs, secrets: secrets, cloud: cloud, automatic: true))
    }

    static func reopen(_ d: Device, _ cloud: AccountsCloud) -> AppModel {
        d.model.close()
        return AppModelHarness.model(root: d.root, prefs: d.prefs, secrets: d.secrets, cloud: cloud, automatic: true)
    }

    static func signIn(_ m: AppModel, _ email: String) async throws {
        let challenge = try await m.startSignIn(email: email)
        try await m.verify(email: email, code: "123456", challenge: challenge)
    }

    static func guestTasks(_ m: AppModel, _ count: Int) throws -> [String] {
        try (1...count).map { try m.workspace.addTask(title: "Guest task \($0)").id }
    }

    @Test func signingInTurnsSyncOnAndMergesTheGuestTasksWithANotice() async throws {
        let cloud = AccountsCloud()
        let (_, personal) = cloud.account("noa@example.invalid")
        let d = Self.device(cloud)
        let ids = try Self.guestTasks(d.model, 3)

        try await Self.signIn(d.model, "noa@example.invalid")

        #expect(d.model.session?.syncEnabled == true)
        #expect(d.model.syncStatus.state == .synced, "\(d.model.syncStatus.message ?? "")")
        #expect(d.model.toast == "Cloud Sync is on · 3 tasks from \(Self.thisDevice) are now in your account")
        for id in ids { #expect(cloud.space(personal).records["task/" + id] != nil) }
        #expect(d.model.workspace.store.outbox().isEmpty)
        let creates = cloud.creates(in: personal).count
        #expect(Set(cloud.creates(in: personal)).count == creates, "each object created once")

        // Again, and after a restart: already on, nothing created twice.
        #expect(await d.model.autoSync(chosen: true) == .alreadyOn)
        let reopened = Self.reopen(d, cloud)
        #expect(await reopened.autoSync(chosen: false) == .alreadyOn)
        await reopened.syncNow()
        #expect(cloud.creates(in: personal).count == creates)
        #expect(reopened.workspace.tasks().filter { $0.title.hasPrefix("Guest task") }.count == 3)
    }

    @Test func thePersonalSpaceIsMadeWhenTheAccountHasNone() async throws {
        let cloud = AccountsCloud()
        let (user, _) = cloud.account("ivo@example.invalid")
        cloud.members[user] = []
        cloud.createsPersonal = true
        let d = Self.device(cloud)
        _ = try Self.guestTasks(d.model, 1)
        try await Self.signIn(d.model, "ivo@example.invalid")
        #expect(cloud.tenantCreates.count == 1)
        #expect(cloud.tenantCreates.first?.string("type") == "personal", "an explicit personal space, never another type")
        #expect(d.model.session?.syncEnabled == true)
        #expect(d.model.toast == "Cloud Sync is on · 1 task from \(Self.thisDevice) is now in your account")
    }

    @Test func withoutAnAccountNothingSyncs() async throws {
        let cloud = AccountsCloud()
        let d = Self.device(cloud)
        _ = try Self.guestTasks(d.model, 2)
        #expect(await d.model.autoSync(chosen: true) == .signedOut)
        #expect(cloud.calls { _, _, _ in true } == 0)
        #expect(d.model.workspace.store.outbox().isEmpty)
    }

    @Test func aServerRefusingSyncForThePlanKeepsEverythingLocalAndTheNextTryTurnsItOn() async throws {
        let cloud = AccountsCloud()
        let (_, personal) = cloud.account("ada@example.invalid")
        cloud.space(personal).syncOffered = false
        let d = Self.device(cloud)
        let ids = try Self.guestTasks(d.model, 2)
        try await Self.signIn(d.model, "ada@example.invalid")
        #expect(d.model.session?.syncEnabled != true)
        #expect(d.model.syncStatus.state == .planRequired)
        #expect(d.model.syncStatus.message == AppModel.syncNotOfferedMessage)
        #expect(cloud.calls { _, _, c in c.contains("/v1/sync/") } == 0)

        // An older server that answers 403 on the first download: nothing sent, off again.
        cloud.space(personal).syncOffered = nil
        cloud.space(personal).paid = false
        #expect(await d.model.autoSync(chosen: false) == .planRequired)
        #expect(d.model.session?.syncEnabled != true)
        #expect(cloud.space(personal).records.isEmpty)

        // The plan allows it now: the app's retry (not a user choice) turns it on.
        cloud.space(personal).paid = true
        #expect(await d.model.autoSync(chosen: false) == .enabled(uploaded: 2))
        for id in ids { #expect(cloud.space(personal).records["task/" + id] != nil) }
    }

    @Test func turnedOffStaysOffUntilTurnedOnOrTheNextSignIn() async throws {
        let cloud = AccountsCloud()
        let (_, personal) = cloud.account("kai@example.invalid")
        let d = Self.device(cloud)
        try await Self.signIn(d.model, "kai@example.invalid")
        #expect(d.model.session?.syncEnabled == true)
        await d.model.pauseSync()
        let queued = try d.model.workspace.addTask(title: "Written while off")
        #expect(d.model.workspace.store.outbox().contains { $0.id == queued.id }, "changes keep being queued")

        let reopened = Self.reopen(d, cloud)
        #expect(await reopened.autoSync(chosen: false) == .turnedOff)
        #expect(reopened.session?.syncEnabled == false)
        #expect(cloud.space(personal).records["task/" + queued.id] == nil)

        // Turning it on (a choice) resumes and sends what waited.
        #expect(await reopened.autoSync(chosen: true) == .enabled(uploaded: 1))
        #expect(cloud.space(personal).records["task/" + queued.id] != nil)
    }

    @Test func mig09_anotherAccountNeverGetsTheFirstAccountsData() async throws {
        let cloud = AccountsCloud()
        let (_, personalA) = cloud.account("first@example.invalid")
        let (_, personalB) = cloud.account("second@example.invalid")
        let d = Self.device(cloud)
        let ids = try Self.guestTasks(d.model, 2)
        try await Self.signIn(d.model, "first@example.invalid")
        #expect(d.model.session?.syncEnabled == true)
        await d.model.signOut(removeData: false)
        #expect(await d.model.autoSync(chosen: false) == .signedOut, "signed out, nothing syncs")

        try await Self.signIn(d.model, "second@example.invalid")
        #expect(d.model.session?.syncEnabled == true)
        for id in ids {
            #expect(d.model.workspace.task(id) == nil, "the first account's data is not shown")
            #expect(cloud.space(personalB).records["task/" + id] == nil, "and never reaches the second account")
            #expect(cloud.space(personalA).records["task/" + id] != nil)
        }
        #expect(d.model.toast == "Cloud Sync is on")
    }
}
