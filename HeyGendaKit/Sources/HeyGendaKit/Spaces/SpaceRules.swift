import Foundation

/// The rules of Todelora Spaces shared with the cloud (space-configs-v1, space-items-v1) and the other apps (Windows
/// `SpaceRules`, the same names, limits and copy; 01-product/SPACES_CATALOGUE.md).
public enum SpaceRules {
    public static let active = "active"
    public static let archived = "archived"

    public static let free = "free"
    /// A Private Space (BL-094, backend ADR 0011): provisioned by an operator assignment and claimed; never created here.
    public static let privateKind = "private"
    public static let privateIdPrefix = "spp_"

    public static let goal = "goal"
    public static let milestone = "milestone"
    public static let routine = "routine"
    public static let metric = "metric"
    public static let measurement = "measurement"
    public static let reflection = "reflection"

    public static let maxConfigs = 50
    public static let maxItems = 20_000
    public static let maxTaskIds = 50
    public static let maxTitleLength = 200
    public static let maxBodyLength = 10_000
    public static let maxNameLength = 64

    /// The tag link object type of a task.
    public static let taskObject = "task"

    /// The derived id of a predefined Space: "sp_" + template.
    public static func configId(_ template: String) -> String { "sp_" + template }

    /// The six free Spaces, bundled (the cloud's space-templates-v1 fixture, copied unchanged into Resources), so Spaces
    /// work offline and without an account. Premium candidates are not listed.
    public static let templates: [SpaceTemplate] = loadTemplates()

    public static func template(_ id: String) -> SpaceTemplate? { templates.first { $0.id == id } }

    /// The approved private templates this version knows (backend tasks.PrivateSpaceTemplates; not in the public
    /// catalogue, never offered for enabling). Private Spaces are owner-only, so they are sensitive like Health.
    public static let privateTemplates: [SpaceTemplate] = [
        SpaceTemplate(id: "todelora", kind: privateKind,
                      categories: ["product_development", "production_readiness", "marketing_research", "commercial_readiness", "security_infrastructure"],
                      itemTypes: [goal, milestone, metric, measurement, reflection], sensitive: true),
    ]

    /// A Private Space configuration: kind private, or the provisioned id (spp_ + 32 hex) if a record lacks the kind.
    public static func isPrivate(_ config: SpaceConfig) -> Bool {
        config.spaceKind == privateKind || config.id.hasPrefix(privateIdPrefix)
    }

    /// The template of a configuration: a private template for a Private Space, a free one otherwise (a free record
    /// never borrows a private template and the other way round). Nil when this version does not know it.
    public static func templateFor(_ config: SpaceConfig) -> SpaceTemplate? {
        isPrivate(config) ? privateTemplates.first { $0.id == config.template } : template(config.template)
    }

    /// Kept out of usage statistics, notification previews and suggestions: Health and every Private Space.
    public static func isSensitive(_ config: SpaceConfig) -> Bool { isPrivate(config) || templateFor(config)?.sensitive == true }

    /// Whether this version knows the template (a later release's Space stays readable, synced and deletable).
    public static func isKnown(_ config: SpaceConfig) -> Bool { templateFor(config) != nil }

    /// Parses space-templates-v1 (only the free templates are offered).
    public static func parseTemplates(_ data: Data) -> [SpaceTemplate] {
        guard let root = (try? JSONValue.parse(data))?.object, let list = root.array("templates") else { return [] }
        return list.compactMap(\.object).compactMap { o -> SpaceTemplate? in
            guard let id = o.string("id"), let kind = o.string("kind"), kind == free else { return nil }
            return SpaceTemplate(id: id, kind: kind, categories: (o.array("categories") ?? []).compactMap(\.string),
                                 itemTypes: (o.array("itemTypes") ?? []).compactMap(\.string),
                                 pressureFree: o.bool("pressureFree") ?? false, sensitive: o.bool("sensitive") ?? false)
        }
    }

    /// The bundled catalogue file, byte for byte.
    static func bundledCatalogue() -> Data? {
        guard let url = Bundle.module.url(forResource: "space-templates-v1", withExtension: "json") else { return nil }
        return try? Data(contentsOf: url)
    }

    private static func loadTemplates() -> [SpaceTemplate] { bundledCatalogue().map(parseTemplates) ?? [] }

    // MARK: Copy

    /// The template's display name (shown when the configuration has no name of its own).
    public static func templateName(_ template: String) -> String {
        switch template {
        case "my_life": return "My Life"
        case "goals": return "Goals"
        case "home": return "Home"
        case "health": return "Health"
        case "family": return "Family"
        case "my_year": return "My Year"
        case "todelora": return "Todelora"
        default: return humanize(template)
        }
    }

    /// The first-open poster's one or two short lines.
    public static func poster(_ template: String) -> String {
        switch template {
        case "my_life": return "Be a little selfish. Make time for what makes you happy."
        case "goals": return "Dream it. Take the next step."
        case "home": return "Make home feel like home."
        case "health": return "Make room for wellbeing."
        case "family": return "More time together. Less to remember."
        case "my_year": return "Make this year yours. Live what you plan."
        case "todelora": return "Your private Space. Only you can see it."
        default: return ""
        }
    }

    /// What the dashboard is for, in one line (the catalogue and the poster).
    public static func description(_ template: String) -> String {
        switch template {
        case "my_life": return "Wishes, experiences, hobbies and rest. No pressure and no overdue counts."
        case "goals": return "Your ambitions, their milestones and the next step for each."
        case "home": return "Recurring chores, upcoming maintenance, repairs and bills."
        case "health": return "Appointments, preventive checks and routines. Kept private: no previews, no suggestions."
        case "family": return "Shared chores, children, shopping and celebrations."
        case "my_year": return "Twelve months of plans, wishes, important dates and reflections."
        case "todelora": return "Private to you: the work of Todelora by workstream. Not shared, no previews, no suggestions."
        default: return ""
        }
    }

    /// What to add first, when a Space is empty.
    public static func emptyHint(_ template: String) -> String {
        switch template {
        case "my_life": return "Add a wish, an experience or some time just for you."
        case "goals": return "Add a goal, then the tasks that take you there."
        case "home": return "Add a chore, a repair or a bill. Repeating tasks can become routines."
        case "health": return "Add an appointment or a check-up you want to remember."
        case "family": return "Add something to do together, a birthday or the shopping."
        case "my_year": return "Add a plan or a wish for this year, or a memory of a month."
        default: return "Add a task to begin."
        }
    }

    /// SF Symbol of a Space in the navigation and on its dashboard.
    public static func symbol(_ template: String) -> String {
        switch template {
        case "my_life": return "sparkles"
        case "goals": return "flag"
        case "home": return "house"
        case "health": return "heart"
        case "family": return "person.2"
        case "my_year": return "calendar"
        case "todelora": return "lock"
        default: return "square.grid.2x2"
        }
    }

    public static func categoryName(_ key: String) -> String {
        switch key {
        case "home_finance": return "Home and finance"
        case "preventive_checks": return "Preventive checks"
        case "shared_chores": return "Shared chores"
        case "personal_wishes": return "Personal wishes"
        case "security_infrastructure": return "Security and infrastructure"
        default: return key.hasPrefix("custom_") ? humanize(String(key.dropFirst("custom_".count))) : humanize(key)
        }
    }

    public static func itemTypeName(_ itemType: String) -> String {
        switch itemType {
        case goal: return "Goal"
        case milestone: return "Milestone"
        case routine: return "Routine"
        case metric: return "Metric"
        case measurement: return "Measurement"
        case reflection: return "Reflection"
        default: return humanize(itemType)
        }
    }

    static func humanize(_ key: String) -> String {
        let text = key.replacingOccurrences(of: "_", with: " ").trimmingCharacters(in: .whitespaces)
        guard let first = text.first else { return key }
        return first.uppercased() + text.dropFirst()
    }

    public static func displayName(_ config: SpaceConfig) -> String {
        let n = config.name?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return n.isEmpty ? templateName(config.template) : n
    }
}
