import CryptoKit
import Foundation
import Testing
@testable import HeyGendaKit

/// Todelora Spaces (BL-091): the same cases as Windows `SpaceTests` where the rules are shared.
@Suite("Todelora Spaces (BL-091)", .serialized)
struct SpaceTests {
    @Test func theSixFreeSpacesComeFromTheBundledContractFixtureUnchanged() throws {
        #expect(SpaceRules.templates.map(\.id) == ["my_life", "goals", "home", "health", "family", "my_year"])
        #expect(SpaceRules.template("my_life")?.pressureFree == true)
        #expect(SpaceRules.template("health")?.sensitive == true)
        #expect(SpaceRules.template("home")?.allows(SpaceRules.routine) == true)
        #expect(SpaceRules.template("home")?.allows(SpaceRules.goal) == false)
        // heygenda-backend contract/fixtures/space-templates-v1.json (BL-091, #34), byte for byte.
        let data = try #require(SpaceRules.bundledCatalogue())
        let hex = SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
        #expect(hex == "6480aea076bdaf4ac85f9ffae908f2339c28749217183c7232463af4ecea1a9e")
        // A private template is never offered for enabling.
        #expect(SpaceRules.template("todelora") == nil)
    }

    @Test func enablingCreatesTheDerivedConfigAndATagButNoTask() throws {
        let ws = try memoryWorkspace()
        ws.store.setValue("1", for: Store.recordsChangesKey)
        let before = ws.tasks().count
        let home = try ws.enableSpace("home")
        #expect(home.id == "sp_home")
        #expect(home.pinned && home.isActive && home.spaceKind == "free")
        #expect(ws.tags().first { $0.id == home.tagId }?.name == "Home")
        #expect(ws.tasks().count == before)
        // The tag and the configuration are queued together, tag first when pushed.
        let kinds = ws.store.outbox().map(\.kind)
        #expect(kinds.contains(.tag) && kinds.contains(.spaceConfig))
        #expect(Kind.tag.pushRank(deleted: false) < Kind.spaceConfig.pushRank(deleted: false))
        // Enabling again changes nothing.
        #expect(try ws.enableSpace("home").id == home.id)
        #expect(ws.spaceConfigs().count == 1)
    }

    @Test func anExistingTagOfTheNameIsPickedUnlessAnotherSpaceMapsIt() throws {
        let ws = try memoryWorkspace()
        let family = try ws.createTag(name: "Family")
        let t = try ws.addTask(title: "Birthday gift")
        try ws.assign(tagId: family.id, objectType: "task", ref: t.id)
        let space = try ws.enableSpace("family")
        #expect(space.tagId == family.id)
        #expect(ws.tasks(inSpace: space.id).map(\.id) == [t.id]) // its tasks are in the Space at once
        // A category tag that maps the Space is never reused as another Space's own tag.
        let c = try ws.ensureSpaceCategory(space.id, key: "shared_chores")
        #expect(ws.tags().first { $0.id == c.tagId }?.name == "Family: Shared chores")
        #expect(throws: SpaceError.self) { try ws.enableSpace("goals", tagId: family.id) }
    }

    @Test func aTaskIsOneTaskInSeveralSpacesAndStaysInItsList() throws {
        let ws = try memoryWorkspace()
        let home = try ws.enableSpace("home")
        let family = try ws.enableSpace("family")
        let t = try ws.addTask(toSpace: home.id, title: "Paint the fence", categoryKey: "maintenance")
        try ws.addTasks(toSpace: family.id, [t.id, t.id])
        #expect(ws.tasks().filter { $0.title == "Paint the fence" }.count == 1)
        #expect(ws.task(t.id)?.listId == ws.defaultListForNewTasks().id)
        #expect(Set(ws.spaces(ofTask: t.id).map(\.id)) == [home.id, family.id])
        #expect(ws.category(in: ws.spaceConfig(home.id)!, taskId: t.id) == "maintenance")
        // Removing it from a Space removes the links only.
        try ws.removeTasks(fromSpace: home.id, [t.id])
        #expect(!ws.spaceContains(home.id, taskId: t.id))
        #expect(ws.task(t.id) != nil)
        #expect(ws.category(in: ws.spaceConfig(home.id)!, taskId: t.id) == nil)
        #expect(ws.spaceContains(family.id, taskId: t.id))
    }

    @Test func turningOffKeepsEverythingAndDeletingKeepsTagsAndTasks() throws {
        let ws = try memoryWorkspace()
        let goals = try ws.enableSpace("goals")
        let t = try ws.addTask(toSpace: goals.id, title: "Run 5 km")
        let goal = try ws.addSpaceItem(goals.id, type: SpaceRules.goal) { $0.title = "Get fit"; $0.taskIds = [t.id] }
        _ = try ws.addSpaceItem(goals.id, type: SpaceRules.milestone) { $0.title = "First run"; $0.parentId = goal.id }
        try ws.disableSpace(goals.id)
        #expect(ws.pinnedSpaces().isEmpty)
        #expect(ws.items(inSpace: goals.id).count == 2)
        #expect(try ws.enableSpace("goals").isActive)
        #expect(ws.tasks(inSpace: goals.id).map(\.id) == [t.id])
        // A tag a Space uses is never deleted.
        #expect(ws.spaceUse(ofTag: goals.tagId) != nil)
        ws.deleteTag(goals.tagId)
        #expect(ws.tags().contains { $0.id == goals.tagId })
        ws.deleteSpace(goals.id)
        #expect(ws.spaceConfig(goals.id) == nil)
        #expect(ws.spaceItems().isEmpty)
        #expect(ws.task(t.id) != nil)
        #expect(ws.tags().contains { $0.id == goals.tagId })
        #expect(ws.spaceUse(ofTag: goals.tagId) == nil)
    }

    @Test func itemsFollowTheContractRules() throws {
        let ws = try memoryWorkspace()
        let home = try ws.enableSpace("home")
        let once = try ws.addTask(toSpace: home.id, title: "Fix the gate")
        // Home has routines only; a routine marks exactly one task.
        #expect(throws: SpaceError.self) { try ws.addSpaceItem(home.id, type: SpaceRules.goal) { $0.title = "A goal" } }
        #expect(throws: SpaceError.self) { try ws.addSpaceItem(home.id, type: SpaceRules.routine) { $0.title = "Chores" } }
        #expect(try ws.addSpaceItem(home.id, type: SpaceRules.routine) { $0.title = "Gate"; $0.taskIds = [once.id, once.id] }.taskIds == [once.id])
        let year = try ws.enableSpace("my_year")
        #expect(throws: SpaceError.self) {
            try ws.addSpaceItem(year.id, type: SpaceRules.goal) { $0.title = "Both"; $0.period = SpacePeriod(year: 2026, quarter: 1, month: 2) }
        }
        #expect(throws: SpaceError.self) { try ws.addSpaceItem(year.id, type: SpaceRules.goal) { $0.title = String(repeating: "x", count: 201) } }
        #expect(throws: SpaceError.self) { try ws.addSpaceItem(year.id, type: SpaceRules.goal) { $0.title = "  " } }
        #expect(throws: SpaceError.self) { try ws.renameSpace(year.id, String(repeating: "n", count: 65)) }
        #expect(SpaceRules.displayName(try ws.renameSpace(year.id, "  ")) == "My Year")
        #expect(SpaceRules.displayName(try ws.renameSpace(year.id, "2026 plans")) == "2026 plans")
    }

    @Test func dashboardCountsEachTaskOnceAndMyLifeHasNoOverdueCount() throws {
        let ws = try memoryWorkspace() // 2026-11-21
        let life = try ws.enableSpace("my_life")
        let late = try ws.addTask(toSpace: life.id, title: "Concert", categoryKey: "experiences", due: CalendarDate("2026-11-01"))
        try ws.addTasks(toSpace: life.id, [late.id])
        let done = try ws.addTask(toSpace: life.id, title: "Read a novel", categoryKey: "books")
        ws.setCompleted(done.id, true)
        let dash = try SpaceDashboard.compute(ws, ws.spaceConfig(life.id)!, now: ws.now())
        #expect(dash.tasks.count == 2)
        #expect(dash.metrics.map(\.label) == ["Open", "Done"])
        #expect(Set(dash.categories.map(\.key)) == ["experiences", "books"])
        #expect(dash.progress == nil)
        let home = try ws.enableSpace("home")
        _ = try ws.addTask(toSpace: home.id, title: "Pay the rent", due: CalendarDate("2026-11-20"))
        _ = try ws.addTask(toSpace: home.id, title: "Boiler check", due: CalendarDate("2026-11-30"))
        try ws.setSpaceShowProgress(home.id, true)
        let h = try SpaceDashboard.compute(ws, ws.spaceConfig(home.id)!, now: ws.now())
        #expect(h.metrics.map(\.label) == ["Open", "Done", "Next 14 days", "Overdue"])
        #expect(h.metrics.first { $0.label == "Overdue" }?.value == 1)
        #expect(h.upcoming.map(\.title) == ["Boiler check"])
        #expect(h.progress == 0)
    }

    @Test func myYearCarriesOnlyApprovedUnfinishedPlansIntoTheNextYear() throws {
        let ws = try memoryWorkspace()
        let year = try ws.enableSpace("my_year")
        let open = try ws.addTask(toSpace: year.id, title: "Book the flights")
        let finished = try ws.addTask(toSpace: year.id, title: "Pick the dates")
        ws.setCompleted(finished.id, true)
        let trip = try ws.addSpaceItem(year.id, type: SpaceRules.goal) { $0.title = "Trip to Japan"; $0.period = SpacePeriod(year: 2026, month: 10); $0.taskIds = [open.id, finished.id] }
        let milestone = try ws.addSpaceItem(year.id, type: SpaceRules.milestone) { $0.title = "Visa"; $0.parentId = trip.id; $0.period = SpacePeriod(year: 2026) }
        let reached = try ws.addSpaceItem(year.id, type: SpaceRules.goal) { $0.title = "Learn to swim"; $0.period = SpacePeriod(year: 2026) }
        try ws.setSpaceItemAchieved(reached.id, true)
        let doneByTasks = try ws.addSpaceItem(year.id, type: SpaceRules.goal) { $0.title = "Dates"; $0.period = SpacePeriod(year: 2026); $0.taskIds = [finished.id] }
        let candidates = ws.carryOverCandidates(year.id, fromYear: 2026).map(\.id)
        #expect(Set(candidates) == [trip.id, milestone.id])
        #expect(!candidates.contains(doneByTasks.id))
        // Nothing until approved; then a new item each with carriedFromId, open tasks only, the month kept.
        #expect(ws.items(inSpace: year.id).count == 4)
        let carried = try ws.carryOver(year.id, approved: [trip.id, milestone.id])
        #expect(carried.count == 2)
        let newTrip = try #require(carried.first { $0.carriedFromId == trip.id })
        #expect(newTrip.period == SpacePeriod(year: 2027, month: 10))
        #expect(newTrip.taskIds == [open.id])
        #expect(carried.first { $0.carriedFromId == milestone.id }?.parentId == newTrip.id)
        #expect(ws.spaceItem(trip.id)?.period?.year == 2026) // history unchanged
        #expect(ws.carryOverCandidates(year.id, fromYear: 2026).isEmpty)
        #expect(ws.tasks().count == 2) // no task created or moved
    }

    @Test func healthTasksAreSensitive() throws {
        let ws = try memoryWorkspace()
        let health = try ws.enableSpace("health")
        let home = try ws.enableSpace("home")
        let checkup = try ws.addTask(toSpace: health.id, title: "Dentist", categoryKey: "appointments")
        let chore = try ws.addTask(toSpace: home.id, title: "Vacuum")
        #expect(ws.isSensitiveTask(checkup.id))
        #expect(!ws.isSensitiveTask(chore.id))
        // Archived Spaces count too; the category tag alone is enough.
        try ws.disableSpace(health.id)
        try ws.removeTasks(fromSpace: health.id, [checkup.id])
        let cat = try ws.ensureSpaceCategory(health.id, key: "appointments")
        try ws.setLinks(cat.tagId, [checkup.id], live: true)
        #expect(ws.isSensitiveTask(checkup.id))
        #expect(Workspace.sensitiveTaskIds(configs: ws.spaceConfigs(), links: ws.links()) == [checkup.id])
    }

    @Test func aSpaceFromANewerVersionIsKeptReadOnlyAndDeletable() throws {
        let ws = try memoryWorkspace()
        let later = SpaceConfig(json: ["id": "sp_garden", "template": "garden", "kind": "free", "tagId": "t1", "state": "active", "pinned": true,
                                      "position": 0, "futureField": ["a": 1], "createdUtc": "2026-11-01T00:00:00Z", "modifiedUtc": "2026-11-01T00:00:00Z"])
        try ws.store.write { try Store.put(.spaceConfig, later.json, in: $0, record: false) }
        #expect(ws.pinnedSpaces().isEmpty)
        #expect(throws: SpaceError.self) { try ws.renameSpace("sp_garden", "Garden") }
        #expect(ws.spaceConfig("sp_garden")?.json["futureField"] != nil)
        ws.deleteSpace("sp_garden")
        #expect(ws.spaceConfig("sp_garden") == nil)
    }

    @Test func exportHasTheSpaceTasksWithTheirListsAndHistory() throws {
        let ws = try memoryWorkspace()
        let home = try ws.enableSpace("home")
        let t = try ws.addTask(toSpace: home.id, title: "Clean the gutters")
        _ = try ws.addTask(title: "Not in the Space")
        ws.setCompleted(t.id, true)
        let doc = ws.exportSpace(home.id)
        #expect(doc.string("format") == "alondra1-todo")
        #expect(doc.array("tasks")?.compactMap { $0.object?.string("title") } == ["Clean the gutters"])
        #expect(doc.array("lists")?.count == 1)
        #expect(doc.array("history")?.count == 1)
    }
}

@Suite("Todelora Spaces: Cloud Sync", .serialized)
struct SpaceSyncTests {
    @Test func configurationsAndItemsSyncAndReachASecondDevice() async throws {
        let cloud = FakeCloud()
        let (a, syncA, _) = try signedInDevice(cloud)
        _ = await syncA.enable(tenantId: "s")
        let home = try a.enableSpace("home")
        let t = try a.addTask(toSpace: home.id, title: "Mow the lawn")
        _ = try a.addSpaceItem(home.id, type: SpaceRules.routine) { $0.title = "Lawn"; $0.taskIds = [t.id] }
        _ = await syncA.syncNow()
        #expect(cloud.records["space_config/sp_home"] != nil)
        #expect(cloud.records.keys.contains { $0.hasPrefix("space_item/") })
        // Push order: the tag before the Space, the Space before its item.
        let kinds = cloud.pushes.flatMap { $0 }.compactMap { $0.string("resource_type") }
        #expect(kinds.firstIndex(of: "tag")! < kinds.firstIndex(of: "space_config")!)
        #expect(kinds.firstIndex(of: "space_config")! < kinds.firstIndex(of: "space_item")!)

        let (b, syncB, _) = try signedInDevice(cloud)
        _ = await syncB.enable(tenantId: "s")
        #expect(b.spaceConfig("sp_home")?.tagId == home.tagId)
        #expect(b.tasks(inSpace: "sp_home").map(\.title) == ["Mow the lawn"])
        #expect(b.items(inSpace: "sp_home").count == 1)
    }

    @Test func twoDevicesEnablingTheSameSpaceOfflineConverge() async throws {
        let cloud = FakeCloud()
        let (a, syncA, _) = try signedInDevice(cloud)
        let (b, syncB, _) = try signedInDevice(cloud)
        _ = await syncA.enable(tenantId: "s")
        _ = await syncB.enable(tenantId: "s")
        let spaceA = try a.enableSpace("goals")
        _ = try a.addTask(toSpace: spaceA.id, title: "From A")
        let spaceB = try b.enableSpace("goals")
        let fromB = try b.addTask(toSpace: spaceB.id, title: "From B")
        _ = await syncA.syncNow()
        _ = await syncB.syncNow() // ALREADY_EXISTS: B adopts A's configuration and moves its task to A's tag
        _ = await syncB.syncNow()
        #expect(b.spaceConfig("sp_goals")?.tagId == spaceA.tagId)
        #expect(b.spaceContains("sp_goals", taskId: fromB.id))
        #expect(b.store.syncIssues().isEmpty)
        _ = await syncA.syncNow()
        #expect(Set(a.tasks(inSpace: "sp_goals").map(\.title)) == ["From A", "From B"])
    }

    @Test func aSpaceDeletedOnAnotherDeviceTakesItsItemsButNotItsTasks() async throws {
        let cloud = FakeCloud()
        let (a, syncA, _) = try signedInDevice(cloud)
        _ = await syncA.enable(tenantId: "s")
        let goals = try a.enableSpace("goals")
        let t = try a.addTask(toSpace: goals.id, title: "Save money")
        _ = try a.addSpaceItem(goals.id, type: SpaceRules.goal) { $0.title = "Emergency fund"; $0.taskIds = [t.id] }
        _ = await syncA.syncNow()
        let (b, syncB, _) = try signedInDevice(cloud)
        _ = await syncB.enable(tenantId: "s")
        #expect(b.items(inSpace: goals.id).count == 1)
        a.deleteSpace(goals.id)
        _ = await syncA.syncNow()
        #expect(cloud.records["space_config/sp_goals"]?.deleted == true)
        _ = await syncB.syncNow()
        #expect(b.spaceConfig(goals.id) == nil)
        #expect(b.spaceItems().isEmpty)
        #expect(b.task(t.id) != nil)
        #expect(b.tags().contains { $0.id == goals.tagId })
    }

    @Test func deletingASpaceAndItsTagGoesSpaceFirst() async throws {
        let cloud = FakeCloud()
        let (a, syncA, _) = try signedInDevice(cloud)
        _ = await syncA.enable(tenantId: "s")
        let home = try a.enableSpace("home")
        _ = await syncA.syncNow()
        cloud.pushes.removeAll()
        a.deleteSpace(home.id)
        a.deleteTag(home.tagId)
        _ = await syncA.syncNow()
        let sent = cloud.pushes.flatMap { $0 }.map { ($0.string("resource_type") ?? "") + ":" + ($0.string("action") ?? "") }
        #expect(sent == ["space_config:delete", "tag:delete"])
    }
}
