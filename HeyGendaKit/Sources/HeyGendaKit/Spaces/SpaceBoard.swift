import Foundation
import GRDB

/// Todelora Spaces on this device (BL-091, backend ADR 0010; same rules as Windows `SpaceBoard`). Membership is a tag
/// link from a canonical task to the Space's tag, so a task is never copied: it stays in its list, My Day and Planned,
/// and is counted once in any number of Spaces. Works offline and without an account; nothing here creates, completes
/// or reschedules a task on its own. Every change is one transaction, queued for Cloud Sync like any other record.
public extension Workspace {

    // MARK: Reading

    /// Every configuration on this device (archived ones and those of templates this version does not know included).
    func spaceConfigs() -> [SpaceConfig] { store.all(SpaceConfig.self) }

    func spaceItems() -> [SpaceItem] { store.all(SpaceItem.self) }

    func spaceConfig(_ id: String) -> SpaceConfig? { store.get(SpaceConfig.self, id) }

    func spaceItem(_ id: String) -> SpaceItem? { store.get(SpaceItem.self, id) }

    func space(forTemplate template: String) -> SpaceConfig? { spaceConfig(SpaceRules.configId(template)) }

    /// The Spaces in the navigation: active and pinned, by position. A Private Space of a template this version does
    /// not know is listed too (shown read-only by its name, BL-094).
    func pinnedSpaces() -> [SpaceConfig] {
        spaceConfigs().filter { $0.isActive && $0.pinned && Workspace.readable($0) }
            .sorted { ($0.position, $0.id) < ($1.position, $1.id) }
    }

    /// Enabled Spaces (active), pinned first, by position.
    func activeSpaces() -> [SpaceConfig] {
        spaceConfigs().filter { $0.isActive && Workspace.readable($0) }
            .sorted { ($0.pinned ? 0 : 1, $0.position, $0.id) < ($1.pinned ? 0 : 1, $1.position, $1.id) }
    }

    /// The person's Private Spaces (BL-094), archived ones included. Never created on this device.
    func privateSpaces() -> [SpaceConfig] {
        spaceConfigs().filter(SpaceRules.isPrivate)
            .sorted { ($0.isActive ? 0 : 1, $0.position, $0.createdUtc, $0.id) < ($1.isActive ? 0 : 1, $1.position, $1.createdUtc, $1.id) }
    }

    internal static func readable(_ c: SpaceConfig) -> Bool { SpaceRules.isKnown(c) || SpaceRules.isPrivate(c) }

    /// Task ids with a live link to the tag.
    func taskIds(taggedWith tagId: String) -> Set<String> {
        Set(links().filter { $0.tagId == tagId && $0.objectType == SpaceRules.taskObject }.map(\.objectRef))
    }

    internal func liveLink(_ tagId: String, _ taskId: String) -> Bool {
        let id = TagRules.linkId(tagId: tagId, objectType: SpaceRules.taskObject, objectRef: taskId)
        return store.get(TagLink.self, id).map { !$0.removed } ?? false
    }

    /// The canonical tasks in a Space: those with a live link to its tag that exist on this device, each once. Open
    /// first, then by due date and position.
    func tasks(inSpace spaceId: String) -> [TodoTask] {
        guard let config = spaceConfig(spaceId) else { return [] }
        let ids = taskIds(taggedWith: config.tagId)
        return tasks().filter { ids.contains($0.id) }.sorted {
            ($0.completed ? 1 : 0, $0.dueDate?.description ?? "9999", $0.position) < ($1.completed ? 1 : 0, $1.dueDate?.description ?? "9999", $1.position)
        }
    }

    func spaceContains(_ spaceId: String, taskId: String) -> Bool {
        guard let config = spaceConfig(spaceId) else { return false }
        return liveLink(config.tagId, taskId)
    }

    /// The active Spaces a task is in.
    func spaces(ofTask taskId: String) -> [SpaceConfig] { activeSpaces().filter { liveLink($0.tagId, taskId) } }

    /// Whether the task is in a sensitive Space (Health or a Private Space, as its own tag or a category's): it stays
    /// out of usage statistics, notification previews and suggestions. Archived Spaces count too.
    func isSensitiveTask(_ taskId: String) -> Bool {
        let tags = Set(spaceConfigs().filter(SpaceRules.isSensitive).flatMap { [$0.tagId] + $0.categories.map(\.tagId) })
        guard !tags.isEmpty else { return false }
        return links().contains { $0.objectType == SpaceRules.taskObject && $0.objectRef == taskId && tags.contains($0.tagId) }
    }

    /// The task ids of every sensitive Space, from configurations and live links already read.
    static func sensitiveTaskIds(configs: [SpaceConfig], links: [TagLink]) -> Set<String> {
        let tags = Set(configs.filter(SpaceRules.isSensitive).flatMap { [$0.tagId] + $0.categories.map(\.tagId) })
        guard !tags.isEmpty else { return [] }
        return Set(links.filter { !$0.removed && $0.objectType == SpaceRules.taskObject && tags.contains($0.tagId) }.map(\.objectRef))
    }

    /// The items of a Space, of one type or all: by period, then creation.
    func items(inSpace spaceId: String, type: String? = nil) -> [SpaceItem] {
        spaceItems().filter { $0.spaceId == spaceId && (type == nil || $0.itemType == type) }.sorted {
            let a = ($0.period?.year ?? 0, $0.period?.month ?? ($0.period?.quarter).map { $0 * 3 } ?? 0, $0.createdUtc)
            let b = ($1.period?.year ?? 0, $1.period?.month ?? ($1.period?.quarter).map { $0 * 3 } ?? 0, $1.createdUtc)
            return a < b
        }
    }

    /// The linked tasks of an item that exist on this device (ids of tasks deleted since are skipped).
    func linkedTasks(_ item: SpaceItem) -> [TodoTask] {
        var seen = Set<String>()
        return item.taskIds.compactMap { id in seen.insert(id).inserted ? task(id) : nil }
    }

    /// The Space that maps the tag (as its own tag or a category), said in words, or nil. A tag a Space uses cannot be
    /// deleted (the cloud answers TAG_IN_USE).
    func spaceUse(ofTag tagId: String) -> String? {
        guard let c = spaceConfigs().first(where: { $0.tagId == tagId || $0.categories.contains { $0.tagId == tagId } }) else { return nil }
        return "The tag is used by the \(SpaceRules.displayName(c)) Space. Delete or change the Space first; renaming the tag is fine."
    }

    /// The category key of a task in a Space (the first category tag it carries), or nil.
    func category(in config: SpaceConfig, taskId: String) -> String? {
        config.categories.first { liveLink($0.tagId, taskId) }?.key
    }

    // MARK: Enable, disable, delete

    /// Enables a predefined Space: picks the tag (the one given, else an existing tag of the Space's name that no other
    /// Space uses, else a new one) and creates the configuration sp_<template> in the same transaction. A Space that was
    /// archived or deleted is enabled again. Enabling creates no task.
    @discardableResult
    func enableSpace(_ template: String, tagId: String? = nil) throws -> SpaceConfig {
        // Only the free catalogue can be turned on; a Private Space exists only through a claimed assignment (BL-094).
        guard SpaceRules.template(template) != nil else { throw SpaceError("This Space is not available.") }
        let id = SpaceRules.configId(template)
        if let existing = spaceConfig(id) {
            if existing.isActive && existing.pinned { return existing }
            let position = nextSpacePosition()
            return try saveSpace(existing) { $0.state = SpaceRules.active; $0.pinned = true; $0.position = position }
        }
        let all = spaceConfigs()
        guard all.count < SpaceRules.maxConfigs else { throw SpaceError("You can have at most \(SpaceRules.maxConfigs) Spaces.") }
        let position = nextSpacePosition()
        let picked: (Tag, Tag?)
        if let tagId {
            guard let t = store.get(Tag.self, tagId) else { throw SpaceError("That tag was deleted.") }
            picked = (t, nil)
        } else {
            picked = try tagForSpace(SpaceRules.templateName(template))
        }
        let tag = picked.0, newTag = picked.1
        if let other = all.first(where: { $0.tagId == tag.id }) {
            throw SpaceError("The tag “\(tag.name)” already belongs to the \(SpaceRules.displayName(other)) Space.")
        }
        let config = SpaceConfig(id: id, template: template, kind: SpaceRules.free, tagId: tag.id, position: position, now: now())
        try store.write { db in
            if let newTag { try Store.put(.tag, newTag.json, in: db) }
            // Deleted before and its deletion already sent: enabled again, it is a new configuration for the cloud.
            if let old = try Store.record(.spaceConfig, id, in: db), old.deletedUtc != nil,
               try Int.fetchOne(db, sql: "SELECT COUNT(*) FROM outbox WHERE kind = ? AND id = ?", arguments: [Kind.spaceConfig.rawValue, id]) == 0 {
                try Store.setSynced(.spaceConfig, id, version: nil, remote: nil, in: db)
            }
            try Store.put(.spaceConfig, config.json, in: db)
        }
        return config
    }

    /// An existing tag of that name is picked (its tasks are in the Space at once), unless it already maps a Space;
    /// then "Name 2", "Name 3"… The tag is returned as new when it has to be created (written with the Space).
    internal func tagForSpace(_ name: String) throws -> (Tag, Tag?) {
        let all = tags()
        let mapped = Set(spaceConfigs().map(\.tagId))
        func named(_ n: String) -> Tag? { all.first { $0.nameKey == TagRules.nameKey(n) } }
        var candidate = name
        var n = 2
        while let existing = named(candidate) {
            if !mapped.contains(existing.id) { return (existing, nil) }
            candidate = "\(name) \(n)"; n += 1
        }
        guard all.count < TagRules.maxTags else { throw SpaceError("You can have at most \(TagRules.maxTags) tags.") }
        let tag = Tag(name: try TagRules.cleanName(candidate), now: now())
        return (tag, tag)
    }

    /// Turns a Space off: archived and out of the navigation. Nothing is deleted; enabling it again shows everything.
    @discardableResult
    func disableSpace(_ id: String) throws -> SpaceConfig {
        try saveSpace(try requireSpace(id)) { $0.state = SpaceRules.archived; $0.pinned = false }
    }

    /// Restores an archived Space: active again and back in the navigation (the way back for a Private Space, which is
    /// never "enabled").
    @discardableResult
    func restoreSpace(_ id: String) throws -> SpaceConfig {
        let position = nextSpacePosition()
        return try saveSpace(try requireSpace(id)) { $0.state = SpaceRules.active; $0.pinned = true; $0.position = position }
    }

    /// Deletes a Space and its items. Its tag, tag links and tasks stay. Only the configuration's deletion is sent; the
    /// cloud deletes its items with it.
    func deleteSpace(_ id: String) {
        try? store.write { db in
            for r in try Store.records(.spaceItem, in: db) where SpaceItem(json: r.json).spaceId == id {
                try Store.tombstone(.spaceItem, r.id, in: db, record: false)
                try db.execute(sql: "DELETE FROM outbox WHERE kind = ? AND id = ?", arguments: [Kind.spaceItem.rawValue, r.id])
            }
            try Store.tombstone(.spaceConfig, id, in: db)
        }
    }

    @discardableResult
    func setSpacePinned(_ id: String, _ pinned: Bool) throws -> SpaceConfig {
        let position = nextSpacePosition()
        return try saveSpace(try requireSpace(id)) { $0.pinned = pinned; if pinned { $0.position = position } }
    }

    @discardableResult
    func setSpaceShowProgress(_ id: String, _ show: Bool) throws -> SpaceConfig {
        try saveSpace(try requireSpace(id)) { $0.showProgress = show }
    }

    @discardableResult
    func renameSpace(_ id: String, _ name: String?) throws -> SpaceConfig {
        let clean = name?.trimmingCharacters(in: .whitespacesAndNewlines)
        let value = clean?.isEmpty == false ? clean : nil
        if let value, value.count > SpaceRules.maxNameLength { throw SpaceError("Space names can be at most \(SpaceRules.maxNameLength) characters.") }
        return try saveSpace(try requireSpace(id)) { $0.name = value }
    }

    /// Moves a pinned Space up (-1) or down (+1) in the navigation.
    func moveSpace(_ id: String, by delta: Int) {
        var pinned = pinnedSpaces()
        guard let i = pinned.firstIndex(where: { $0.id == id }), pinned.indices.contains(i + delta) else { return }
        pinned.swapAt(i, i + delta)
        let stamp = now()
        try? store.write { db in
            for (n, c) in pinned.enumerated() where c.position != Double(n) {
                var next = c
                next.position = Double(n)
                next.modifiedUtc = stamp
                try Store.put(.spaceConfig, next.json, in: db)
            }
        }
    }

    /// The first-open poster was dismissed: it is not shown again, here or on the other devices.
    func completeSpaceOnboarding(_ id: String) throws {
        let config = try requireSpace(id)
        guard config.onboardingCompletedUtc == nil else { return }
        let stamp = now()
        try saveSpace(config) { $0.onboardingCompletedUtc = stamp }
    }

    /// Adds a category of the template to the Space, picking or creating its tag ("My Life: Hobbies").
    @discardableResult
    func ensureSpaceCategory(_ id: String, key: String) throws -> SpaceCategory {
        let config = try requireSpace(id)
        if let existing = config.categories.first(where: { $0.key == key }), store.get(Tag.self, existing.tagId) != nil { return existing }
        let (tag, newTag) = try tagForSpace(SpaceRules.templateName(config.template) + ": " + SpaceRules.categoryName(key))
        let category = SpaceCategory(key: key, tagId: tag.id)
        var next = config
        next.categories = config.categories.filter { $0.key != key } + [category]
        next.modifiedUtc = now()
        try guardKnown(config)
        try store.write { db in
            if let newTag { try Store.put(.tag, newTag.json, in: db) }
            try Store.put(.spaceConfig, self.fixedIdentity(next, from: config).json, in: db)
        }
        return category
    }

    // MARK: Membership

    /// A new task in a Space: one task in the default list (or `listId`) plus a link to the Space's tag (and a category
    /// tag), in one transaction. The task shows in its list, My Day and Planned like any other.
    @discardableResult
    func addTask(toSpace spaceId: String, title: String, categoryKey: String? = nil, listId: String? = nil, due: CalendarDate? = nil) throws -> TodoTask {
        let config = try requireSpace(spaceId)
        guard let clean = TaskRules.cleanTitle(title) else { throw SpaceError("Enter a title for the task.") }
        let category = try categoryKey.map { try ensureSpaceCategory(spaceId, key: $0) }
        let target = listId.flatMap(list) ?? defaultListForNewTasks()
        var t = TodoTask(listId: target.id, title: clean, position: (tasks().map(\.position).max() ?? 0) + 1, now: now())
        t.dueDate = due
        let stamp = now()
        try store.write { db in
            try Store.put(.task, t.json, in: db)
            for tagId in [config.tagId] + (category.map { [$0.tagId] } ?? []) {
                try Store.put(.tagLink, TagLink(tagId: tagId, objectType: SpaceRules.taskObject, objectRef: t.id, now: stamp).json, in: db)
            }
        }
        reminders.sync(task: t)
        return t
    }

    /// Adds existing tasks to a Space (a link each; tasks already in it are left alone, nothing is duplicated).
    func addTasks(toSpace spaceId: String, _ taskIds: [String]) throws {
        let config = try requireSpace(spaceId)
        try setLinks(config.tagId, Array(Set(taskIds)).filter { task($0) != nil }, live: true)
    }

    /// Removes tasks from a Space: their links become removed (the Space's category tags too). The tasks themselves are
    /// never changed or deleted.
    func removeTasks(fromSpace spaceId: String, _ taskIds: [String]) throws {
        let config = try requireSpace(spaceId)
        let ids = Array(Set(taskIds))
        try setLinks(config.tagId, ids, live: false)
        for c in config.categories where store.get(Tag.self, c.tagId) != nil { try setLinks(c.tagId, ids, live: false) }
    }

    /// Sets the live state of the tag's links to these tasks in one transaction (the derived link id comes back).
    internal func setLinks(_ tagId: String, _ taskIds: [String], live: Bool) throws {
        let stamp = now()
        try store.write { db in
            for taskId in taskIds {
                let id = TagRules.linkId(tagId: tagId, objectType: SpaceRules.taskObject, objectRef: taskId)
                let existing = try Store.record(.tagLink, id, in: db).flatMap { $0.deletedUtc == nil ? TagLink(json: $0.json) : nil }
                if let existing, existing.removed == !live { continue }
                if existing == nil && !live { continue }
                var link = existing ?? TagLink(tagId: tagId, objectType: SpaceRules.taskObject, objectRef: taskId, now: stamp)
                link.removed = !live
                link.json["modifiedUtc"] = Instant.json(stamp)
                try Store.put(.tagLink, link.json, in: db)
            }
        }
    }

    // MARK: Items

    /// Adds a typed item (goal, milestone, routine, reflection…) the template allows. Never creates a task.
    @discardableResult
    func addSpaceItem(_ spaceId: String, type itemType: String, _ configure: (inout SpaceItem) -> Void) throws -> SpaceItem {
        let config = try requireSpace(spaceId)
        guard let template = SpaceRules.templateFor(config), template.allows(itemType) else {
            throw SpaceError("\(SpaceRules.displayName(config)) has no \(SpaceRules.itemTypeName(itemType).lowercased())s.")
        }
        guard spaceItems().count < SpaceRules.maxItems else { throw SpaceError("This Space is full.") }
        var item = SpaceItem(spaceId: spaceId, itemType: itemType, now: now())
        configure(&item)
        try validate(config, &item)
        try store.write { try Store.put(.spaceItem, item.json, in: $0) }
        return item
    }

    @discardableResult
    func updateSpaceItem(_ id: String, _ change: (inout SpaceItem) -> Void) throws -> SpaceItem {
        guard let item = spaceItem(id) else { throw SpaceError("That item was deleted.") }
        var next = item
        change(&next)
        // Identity and type never change.
        next.json["id"] = .string(item.id)
        next.json["spaceId"] = .string(item.spaceId)
        next.json["itemType"] = .string(item.itemType)
        next.modifiedUtc = now()
        try validate(try requireSpace(item.spaceId), &next)
        try store.write { try Store.put(.spaceItem, next.json, in: $0) }
        return next
    }

    /// Deletes an item; a goal's milestones and a metric's measurements go with it (the cloud does the same).
    func deleteSpaceItem(_ id: String) {
        try? store.write { db in
            for r in try Store.records(.spaceItem, in: db) where SpaceItem(json: r.json).parentId == id {
                try Store.tombstone(.spaceItem, r.id, in: db, record: false)
                try db.execute(sql: "DELETE FROM outbox WHERE kind = ? AND id = ?", arguments: [Kind.spaceItem.rawValue, r.id])
            }
            try Store.tombstone(.spaceItem, id, in: db)
        }
    }

    /// Marks a goal or milestone achieved (or not). Linked tasks are not touched.
    @discardableResult
    func setSpaceItemAchieved(_ id: String, _ achieved: Bool) throws -> SpaceItem {
        let stamp = now()
        return try updateSpaceItem(id) { $0.achievedUtc = achieved ? stamp : nil }
    }

    internal func validate(_ config: SpaceConfig, _ item: inout SpaceItem) throws {
        item.title = item.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if item.title.count > SpaceRules.maxTitleLength { throw SpaceError("Titles can be at most \(SpaceRules.maxTitleLength) characters.") }
        if item.itemType != SpaceRules.reflection && item.itemType != SpaceRules.measurement && item.title.isEmpty { throw SpaceError("Enter a title.") }
        if let body = item.body, body.count > SpaceRules.maxBodyLength { throw SpaceError("Notes can be at most \(SpaceRules.maxBodyLength) characters.") }
        var seen = Set<String>()
        item.taskIds = item.taskIds.filter { seen.insert($0).inserted }
        if item.taskIds.count > SpaceRules.maxTaskIds { throw SpaceError("An item can link at most \(SpaceRules.maxTaskIds) tasks.") }
        if item.itemType == SpaceRules.routine && item.taskIds.count != 1 { throw SpaceError("A routine marks exactly one repeating task.") }
        if let key = item.categoryKey, !config.categories.contains(where: { $0.key == key }) { throw SpaceError("Choose one of the Space's categories.") }
        if let parent = item.parentId {
            let wanted = item.itemType == SpaceRules.measurement ? SpaceRules.metric : SpaceRules.goal
            guard let p = spaceItem(parent), p.spaceId == item.spaceId, p.itemType == wanted else { throw SpaceError("The item it belongs to was deleted.") }
        }
        if let p = item.period, p.quarter != nil, p.month != nil { throw SpaceError("Choose a quarter or a month, not both.") }
    }

    // MARK: My Year carry-over

    /// What could be carried from `fromYear` into the next year: My Year goals and milestones of that year that are not
    /// achieved, not done by their linked tasks, and not carried already. Only a preview: nothing is created until the
    /// person approves (`carryOver`).
    func carryOverCandidates(_ spaceId: String, fromYear: Int) -> [SpaceItem] {
        let carried = Set(spaceItems().compactMap(\.carriedFromId))
        return items(inSpace: spaceId).filter { i in
            (i.itemType == SpaceRules.goal || i.itemType == SpaceRules.milestone) && i.period?.year == fromYear
                && i.achievedUtc == nil && !carried.contains(i.id) && !SpaceDashboard.doneByTasks(linkedTasks(i))
        }
    }

    /// Carries the approved items into the next year: a new item each, with carriedFromId and the same month or quarter
    /// of the next year. The earlier items stay unchanged as history. Linked tasks are linked again (open ones only),
    /// never copied or moved.
    @discardableResult
    func carryOver(_ spaceId: String, approved ids: [String]) throws -> [SpaceItem] {
        _ = try requireSpace(spaceId)
        let carried = Set(spaceItems().compactMap(\.carriedFromId))
        let stamp = now()
        var created: [String: SpaceItem] = [:]
        var order: [String] = []
        for id in ids where !order.contains(id) {
            guard let source = spaceItem(id), source.spaceId == spaceId, let period = source.period, !carried.contains(id) else { continue }
            var next = SpaceItem(spaceId: spaceId, itemType: source.itemType, now: stamp)
            for key in ["title", "body", "parentId", "categoryKey", "unit", "target", "trackConsistency"] { if let v = source.json[key] { next.json[key] = v } }
            next.carriedFromId = source.id
            next.period = SpacePeriod(year: period.year + 1, quarter: period.quarter, month: period.month)
            next.taskIds = source.taskIds.filter { task($0).map { !$0.completed } ?? false }
            created[source.id] = next
            order.append(id)
        }
        // A carried milestone stays with its goal when the goal is carried too.
        for (k, item) in created { if let p = item.parentId, let parent = created[p] { created[k]?.parentId = parent.id } }
        var out: [SpaceItem] = []
        // Goals before their milestones (validation checks the parent).
        let sorted = order.compactMap { created[$0] }.sorted { ($0.parentId == nil ? 0 : 1) < ($1.parentId == nil ? 0 : 1) }
        try store.write { db in
            for item in sorted {
                try Store.put(.spaceItem, item.json, in: db)
                out.append(item)
            }
        }
        return out
    }

    // MARK: Helpers

    internal func requireSpace(_ id: String) throws -> SpaceConfig {
        guard let c = spaceConfig(id) else { throw SpaceError("That Space was deleted.") }
        return c
    }

    internal func nextSpacePosition() -> Double {
        (spaceConfigs().filter { $0.pinned && $0.isActive }.map { $0.position + 1 }.max()) ?? 0
    }

    internal func guardKnown(_ config: SpaceConfig) throws {
        if !SpaceRules.isKnown(config) { throw SpaceError("This Space comes from a newer version of Todelora. You can still delete it here.") }
    }

    /// Never changed here: the cloud refuses a change of a Private Space's template, kind or tag, and a Space's id is its identity.
    internal func fixedIdentity(_ next: SpaceConfig, from config: SpaceConfig) -> SpaceConfig {
        var out = next
        for key in ["id", "template", "kind", "tagId"] { out.json.put(key, config.json[key]) }
        return out
    }

    @discardableResult
    internal func saveSpace(_ config: SpaceConfig, _ change: (inout SpaceConfig) -> Void) throws -> SpaceConfig {
        try guardKnown(config)
        var next = config
        change(&next)
        next = fixedIdentity(next, from: config)
        next.modifiedUtc = now()
        try store.write { try Store.put(.spaceConfig, next.json, in: $0) }
        return next
    }

    /// The Space's tasks as a to-do export (the TodoTransfer format, so it can be imported again): its tasks, each once,
    /// with their lists, the lists' groups and their completion history. Space items are not part of it.
    func exportSpace(_ spaceId: String, exportedAt: Date? = nil) -> JSONObject {
        let inSpace = tasks(inSpace: spaceId)
        let ids = Set(inSpace.map(\.id))
        let listIds = Set(inSpace.map(\.listId))
        let lists = lists().filter { listIds.contains($0.id) }
        let groupIds = Set(lists.compactMap(\.groupId))
        var doc: JSONObject = ["format": "alondra1-todo", "version": 1]
        doc["exportedUtc"] = Instant.json(exportedAt ?? now())
        doc["groups"] = .array(groups().filter { groupIds.contains($0.id) }.map { .object($0.json) })
        doc["lists"] = .array(lists.map { .object($0.json) })
        doc["tasks"] = .array(inSpace.sorted { $0.position < $1.position }.map { .object($0.json) })
        doc["history"] = .array(store.completions().filter { ids.contains($0.taskId) }.map { .object($0.json) })
        return doc
    }
}
