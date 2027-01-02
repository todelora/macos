import Foundation

/// One count on a Space dashboard.
public struct SpaceMetric: Hashable, Sendable {
    public let label: String
    public let value: Int
}

/// One bar of a dashboard chart (a category or a month): done and total, each task counted once.
public struct SpaceBar: Hashable, Sendable, Identifiable {
    public let key: String
    public let label: String
    public let done: Int
    public let total: Int
    public var id: String { key }
    public var share: Double { total == 0 ? 0 : Double(done) / Double(total) }
}

/// A goal or milestone with its progress from the linked tasks that exist on this device.
public struct SpaceGoalRow: Hashable, Sendable, Identifiable {
    public let item: SpaceItem
    public let done: Int
    public let total: Int
    public let achieved: Bool
    public let milestones: [SpaceItem]
    public var id: String { item.id }
}

public struct SpaceRoutine: Hashable, Sendable, Identifiable {
    public let item: SpaceItem
    public let task: TodoTask
    public var id: String { item.id }
}

/// What a Space dashboard shows, computed from the canonical tasks only (each task id once, however many tags or items
/// name it). No scores, streaks or advice: counts of the person's own tasks, progress only when the Space shows
/// progress, and no overdue count in a pressure-free Space (My Life). Same rules as Windows `SpaceDashboard`.
public struct SpaceDashboard: Sendable {
    public let config: SpaceConfig
    public let template: SpaceTemplate
    public let tasks: [TodoTask]
    public let metrics: [SpaceMetric]
    /// Done out of all tasks, when the Space shows progress; nil otherwise.
    public let progress: Double?
    public let categories: [SpaceBar]
    /// My Year: the twelve months of the selected year (tasks by due date, plans by period).
    public let months: [SpaceBar]
    public let upcoming: [TodoTask]
    public let goals: [SpaceGoalRow]
    public let reflections: [SpaceItem]
    public let routines: [SpaceRoutine]
    public let year: Int

    public var isEmpty: Bool { tasks.isEmpty && goals.isEmpty && reflections.isEmpty && routines.isEmpty }
    public var doneCount: Int { tasks.filter(\.completed).count }

    /// A goal or milestone with linked tasks counts as done when every linked task that exists here is done.
    public static func doneByTasks(_ linked: [TodoTask]) -> Bool { !linked.isEmpty && linked.allSatisfy(\.completed) }

    public static func compute(_ ws: Workspace, _ config: SpaceConfig, now: Date, year: Int? = nil) throws -> SpaceDashboard {
        guard let template = SpaceRules.templateFor(config) else { throw SpaceError("This Space comes from a newer version of Todelora.") }
        let today = CalendarDate(now, in: ws.zone)
        var seen = Set<String>()
        let tasks = ws.tasks(inSpace: config.id).filter { seen.insert($0.id).inserted }
        let selectedYear = year ?? today.year
        let open = tasks.filter { !$0.completed }.count
        let done = tasks.count - open
        let soon = today.adding(days: 14)
        let upcoming = tasks.filter { t in
            guard !t.completed, let d = t.dueDate else { return false }
            return d >= today && d <= soon
        }.sorted { ($0.dueDate!, $0.dueTime?.secondsOfDay ?? -1) < ($1.dueDate!, $1.dueTime?.secondsOfDay ?? -1) }

        var metrics = [SpaceMetric(label: "Open", value: open), SpaceMetric(label: "Done", value: done)]
        if !upcoming.isEmpty || ["home", "health", "family"].contains(template.id) {
            metrics.append(SpaceMetric(label: "Next 14 days", value: upcoming.count))
        }
        // A pressure-free Space never counts what is late.
        if !template.pressureFree {
            metrics.append(SpaceMetric(label: "Overdue", value: tasks.filter { TaskRules.isOverdue($0, now: now, zone: ws.zone) }.count))
        }

        let categories = config.categories.map { c -> SpaceBar in
            let ids = ws.taskIds(taggedWith: c.tagId)
            let inCategory = tasks.filter { ids.contains($0.id) }
            return SpaceBar(key: c.key, label: SpaceRules.categoryName(c.key), done: inCategory.filter(\.completed).count, total: inCategory.count)
        }.filter { $0.total > 0 }

        let items = ws.items(inSpace: config.id)
        let isYear = template.id == "my_year"
        let goals = items.filter { $0.itemType == SpaceRules.goal || ($0.itemType == SpaceRules.milestone && $0.parentId == nil) }
            .filter { !isYear || $0.period == nil || $0.period?.year == selectedYear }
            .map { i -> SpaceGoalRow in
                let milestones = items.filter { $0.itemType == SpaceRules.milestone && $0.parentId == i.id }
                var ids = Set<String>()
                let linked = (ws.linkedTasks(i) + milestones.flatMap(ws.linkedTasks)).filter { ids.insert($0.id).inserted }
                let achieved = i.achievedUtc != nil || doneByTasks(ws.linkedTasks(i))
                return SpaceGoalRow(item: i, done: linked.filter(\.completed).count, total: linked.count, achieved: achieved, milestones: milestones)
            }

        var months: [SpaceBar] = []
        if isYear {
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("MMM")
            f.timeZone = TimeZone(identifier: "UTC")
            for m in 1...12 {
                let inMonth = tasks.filter { $0.dueDate.map { $0.year == selectedYear && $0.month == m } ?? false }
                let plans = items.filter { $0.itemType != SpaceRules.reflection && $0.period?.year == selectedYear && $0.period?.month == m }.count
                months.append(SpaceBar(key: String(m), label: f.string(from: CalendarDate(year: selectedYear, month: m, day: 1).utcMidnight),
                                       done: inMonth.filter(\.completed).count, total: inMonth.count + plans))
            }
        }

        let reflections = items.filter { $0.itemType == SpaceRules.reflection && (!isYear || $0.period == nil || $0.period?.year == selectedYear) }
            .sorted { $0.createdUtc > $1.createdUtc }
        let routines = items.filter { $0.itemType == SpaceRules.routine }
            .compactMap { i in ws.linkedTasks(i).first.map { SpaceRoutine(item: i, task: $0) } }

        return SpaceDashboard(config: config, template: template, tasks: tasks, metrics: metrics,
                              progress: config.showProgress && !tasks.isEmpty ? Double(done) / Double(tasks.count) : nil,
                              categories: categories, months: months, upcoming: upcoming, goals: goals,
                              reflections: reflections, routines: routines, year: selectedYear)
    }
}
