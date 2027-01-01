import Foundation

// MARK: - Todelora Spaces (BL-091, backend ADR 0010; cloud space-configs-v1, space-items-v1)

/// One Space category: a template key and the tag that marks its tasks.
public struct SpaceCategory: Hashable, Sendable {
    public var key: String
    public var tagId: String
    public init(key: String, tagId: String) { self.key = key; self.tagId = tagId }
    var json: JSONValue { .object(["key": .string(key), "tagId": .string(tagId)]) }
}

/// One enabled Todelora Space: a dashboard over the one task engine (not the tenant "space" records live in). A task is
/// in the Space exactly when it has a live tag link to `tagId`. Predefined Spaces have the derived id "sp_" + template,
/// so two devices enabling the same Space offline converge. Fields of later contract versions stay in `json`.
public struct SpaceConfig: ContractObject {
    public static let kind = Kind.spaceConfig
    public var json: JSONObject
    public init(json: JSONObject) { self.json = json }
    public init(id: String, template: String, kind: String, tagId: String, position: Double, now: Date) {
        json = ["id": .string(id), "template": .string(template), "kind": .string(kind), "tagId": .string(tagId), "categories": [],
                "state": .string(SpaceRules.active), "pinned": true, "position": .double(position), "showProgress": false,
                "createdUtc": Instant.json(now), "modifiedUtc": Instant.json(now)]
    }

    public var template: String { json.string("template") ?? "" }
    /// free, or private for a Private Space (BL-094); set by the cloud from the template.
    public var spaceKind: String? { json.string("kind") }
    /// Optional display name; nil shows the template's name.
    public var name: String? { get { json.string("name") } set { json.put("name", newValue) } }
    public var tagId: String { json.string("tagId") ?? "" }
    public var categories: [SpaceCategory] {
        get {
            (json.array("categories") ?? []).compactMap { v in
                guard let o = v.object, let k = o.string("key"), let t = o.string("tagId") else { return nil }
                return SpaceCategory(key: k, tagId: t)
            }
        }
        set { json["categories"] = .array(newValue.map(\.json)) }
    }
    public var state: String { get { json.string("state") ?? SpaceRules.active } set { json["state"] = .string(newValue) } }
    public var pinned: Bool { get { json.bool("pinned") ?? false } set { json["pinned"] = .bool(newValue) } }
    public var position: Double { get { json.double("position") ?? 0 } set { json["position"] = .double(newValue) } }
    public var showProgress: Bool { get { json.bool("showProgress") ?? false } set { json["showProgress"] = .bool(newValue) } }
    public var onboardingCompletedUtc: Date? {
        get { Instant.parse(json.string("onboardingCompletedUtc")) }
        set { json.put("onboardingCompletedUtc", newValue.map(Instant.json)) }
    }
    public var createdUtc: String { json.string("createdUtc") ?? "" }
    public var modifiedUtc: Date? { get { Instant.parse(json.string("modifiedUtc")) } set { json.put("modifiedUtc", newValue.map(Instant.json)) } }
    public var isActive: Bool { state == SpaceRules.active }
}

/// My Year plans and reflections: a year, optionally a quarter or a month (not both).
public struct SpacePeriod: Hashable, Sendable {
    public var year: Int
    public var quarter: Int?
    public var month: Int?
    public init(year: Int, quarter: Int? = nil, month: Int? = nil) { self.year = year; self.quarter = quarter; self.month = month }
    init?(json: JSONObject?) {
        guard let json, let y = json.int("year") else { return nil }
        year = Int(y); quarter = json.int("quarter").map(Int.init); month = json.int("month").map(Int.init)
    }
    var json: JSONValue {
        var o: JSONObject = ["year": .int(Int64(year))]
        o.put("quarter", quarter.map { .int(Int64($0)) })
        o.put("month", month.map { .int(Int64($0)) })
        return .object(o)
    }
}

/// Typed non-task information of a Space: goal, milestone, routine, metric, measurement or reflection. Items link
/// canonical tasks by id and are never completable copies of tasks; progress comes from the linked tasks. Ids of tasks
/// this device does not have (deleted since) are skipped, never shown.
public struct SpaceItem: ContractObject {
    public static let kind = Kind.spaceItem
    public var json: JSONObject
    public init(json: JSONObject) { self.json = json }
    public init(id: String = Ids.newId(), spaceId: String, itemType: String, now: Date) {
        json = ["id": .string(id), "spaceId": .string(spaceId), "itemType": .string(itemType), "title": "", "taskIds": [],
                "trackConsistency": false, "source": .object(["kind": "manual"]), "createdUtc": Instant.json(now), "modifiedUtc": Instant.json(now)]
    }

    public var spaceId: String { json.string("spaceId") ?? "" }
    public var itemType: String { json.string("itemType") ?? "" }
    public var title: String { get { json.string("title") ?? "" } set { json["title"] = .string(newValue) } }
    public var body: String? { get { json.string("body") } set { json.put("body", newValue) } }
    public var parentId: String? { get { json.string("parentId") } set { json.put("parentId", newValue) } }
    public var taskIds: [String] {
        get { (json.array("taskIds") ?? []).compactMap(\.string) }
        set { json["taskIds"] = .array(newValue.map(JSONValue.string)) }
    }
    public var categoryKey: String? { get { json.string("categoryKey") } set { json.put("categoryKey", newValue) } }
    public var period: SpacePeriod? { get { SpacePeriod(json: json.object("period")) } set { json.put("period", newValue?.json) } }
    public var achievedUtc: Date? { get { Instant.parse(json.string("achievedUtc")) } set { json.put("achievedUtc", newValue.map(Instant.json)) } }
    public var carriedFromId: String? { get { json.string("carriedFromId") } set { json.put("carriedFromId", newValue) } }
    public var createdUtc: String { json.string("createdUtc") ?? "" }
    public var modifiedUtc: Date? { get { Instant.parse(json.string("modifiedUtc")) } set { json.put("modifiedUtc", newValue.map(Instant.json)) } }
}

/// A predefined Space as the cloud describes it (contract/fixtures/space-templates-v1.json).
public struct SpaceTemplate: Hashable, Sendable, Identifiable {
    public let id: String
    public let kind: String
    public let categories: [String]
    public let itemTypes: [String]
    /// My Life: no productivity pressure, so no overdue counts.
    public let pressureFree: Bool
    /// Health and every Private Space: kept out of usage statistics, notification previews and suggestions.
    public let sensitive: Bool

    public init(id: String, kind: String, categories: [String], itemTypes: [String], pressureFree: Bool = false, sensitive: Bool = false) {
        self.id = id; self.kind = kind; self.categories = categories; self.itemTypes = itemTypes
        self.pressureFree = pressureFree; self.sensitive = sensitive
    }

    public func allows(_ itemType: String) -> Bool { itemTypes.contains(itemType) }
}

public struct SpaceError: Error, LocalizedError, Sendable, Equatable {
    public let message: String
    public init(_ message: String) { self.message = message }
    public var errorDescription: String? { message }
}

/// One Private Space of the signed-in account, as POST /v1/private-spaces/claim answers it (BL-094). No address.
public struct ClaimedPrivateSpace: Hashable, Sendable {
    public let spaceConfigId: String
    public let displayName: String
    public let template: String
    public let isNew: Bool
}
