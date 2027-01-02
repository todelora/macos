import HeyGendaKit
import SwiftUI
import UniformTypeIdentifiers

// Todelora Spaces (BL-091, backend ADR 0010): the catalogue and one Space's dashboard, shared by the Mac and the
// iPhone. Same screens and copy as Windows `SpacesPane`. Nothing here creates, completes or reschedules a task unless
// the person asks for it; a task stays one task in its list, My Day and Planned.

public extension AppModel {
    /// The Spaces in the navigation (active and pinned, by position), from the loaded state.
    var pinnedSpaces: [SpaceConfig] {
        spaceConfigs.filter { $0.isActive && $0.pinned && (SpaceRules.isKnown($0) || SpaceRules.isPrivate($0)) }
            .sorted { ($0.position, $0.id) < ($1.position, $1.id) }
    }

    /// A task linked to a Private Space's tag or one of its category tags (BL-094), from the loaded state.
    func isPrivateSpaceTask(_ taskId: String) -> Bool {
        let tags = Set(spaceConfigs.filter(SpaceRules.isPrivate).flatMap { [$0.tagId] + $0.categories.map(\.tagId) })
        guard !tags.isEmpty else { return false }
        return tagLinks.contains { $0.objectType == SpaceRules.taskObject && $0.objectRef == taskId && tags.contains($0.tagId) }
    }

    /// Open tasks in a Space (the navigation count), from the loaded tasks and links.
    func openCount(inSpace spaceId: String) -> Int {
        guard let c = spaceConfigs.first(where: { $0.id == spaceId }) else { return 0 }
        let ids = Set(tagLinks.filter { $0.tagId == c.tagId && $0.objectType == SpaceRules.taskObject }.map(\.objectRef))
        return tasks.filter { ids.contains($0.id) && !$0.completed }.count
    }
}

/// The catalogue: the six free Spaces, each turned on or off; Spaces of a newer version stay deletable.
public struct SpacesCatalogue: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    let compact: Bool
    @State private var deleting: SpaceConfig?

    public init(compact: Bool) { self.compact = compact }

    public var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                Text("Spaces").appFont(compact ? 28 : 22, .bold).foregroundStyle(p.text).accessibilityAddTraits(.isHeader)
                Text("Spaces gather tasks around a part of your life. A task can be in several Spaces and is still one task: completing or deleting it works as everywhere else. Turning a Space off hides it and deletes nothing.")
                    .font(.app(.subheadline)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
                LazyVGrid(columns: [GridItem(.adaptive(minimum: compact ? 280 : 240), spacing: Space.m)], spacing: Space.m) {
                    ForEach(SpaceRules.templates) { t in card(t) }
                }
                .accessibilityElement(children: .contain).accessibilityLabel("Available Spaces")
                privateSpaces
                let unknown = model.spaceConfigs.filter { !SpaceRules.isKnown($0) && !SpaceRules.isPrivate($0) }
                if !unknown.isEmpty {
                    SectionHeader("From a newer version")
                    ForEach(unknown) { c in
                        HStack {
                            Text(SpaceRules.displayName(c)).foregroundStyle(p.text)
                            Spacer()
                            Button("Delete…", role: .destructive) { deleting = c }
                                .accessibilityLabel("Delete the \(SpaceRules.displayName(c)) Space")
                        }
                    }
                }
            }
            .padding(.horizontal, compact ? Space.screen : Space.l)
            .padding(.vertical, Space.l)
        }
        .spaceDeleteDialog($deleting)
    }

    /// The person's Private Spaces (BL-094): set up for their account by Todelora, never created here, so there is no
    /// "Turn on" for them. Each can be opened (or restored when archived), archived and deleted.
    @ViewBuilder var privateSpaces: some View {
        let list = model.spaceConfigs.filter(SpaceRules.isPrivate)
            .sorted { ($0.isActive ? 0 : 1, $0.position, $0.createdUtc, $0.id) < ($1.isActive ? 0 : 1, $1.position, $1.createdUtc, $1.id) }
        if !list.isEmpty {
            SectionHeader("Private Spaces")
            Text("Only you can see these. They were set up for your account; you can rename, archive, export or delete them.")
                .font(.app(.subheadline)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
            ForEach(list) { c in
                let name = SpaceRules.displayName(c)
                HStack(spacing: Space.s) {
                    Image(systemName: SpaceRules.symbol(c.template)).foregroundStyle(p.accent).accessibilityHidden(true)
                    Text(name + (c.isActive ? "" : " · archived")).foregroundStyle(p.text).lineLimit(1)
                    Spacer()
                    if c.isActive {
                        Button("Open") { model.openSpaceRequest = .space(c.id) }.primaryButton().accessibilityLabel("Open \(name)")
                        if SpaceRules.isKnown(c) {
                            Button("Archive") { model.attempt { _ = try model.workspace.disableSpace(c.id) } }.accessibilityLabel("Archive \(name)")
                        }
                    } else if SpaceRules.isKnown(c) {
                        Button("Restore") {
                            model.attempt { let r = try model.workspace.restoreSpace(c.id); model.openSpaceRequest = .space(r.id) }
                        }
                        .primaryButton()
                        .accessibilityLabel("Restore \(name)")
                    }
                    Button("Delete…", role: .destructive) { deleting = c }.accessibilityLabel("Delete the \(name) Space")
                }
                .accessibilityElement(children: .contain)
                .accessibilityLabel("\(name), private\(c.isActive ? "" : ", archived")")
            }
        }
    }

    func card(_ t: SpaceTemplate) -> some View {
        let config = model.spaceConfigs.first { $0.id == SpaceRules.configId(t.id) }
        let on = config?.isActive == true
        let name = config.map(SpaceRules.displayName) ?? SpaceRules.templateName(t.id)
        return Card {
            VStack(alignment: .leading, spacing: Space.s) {
                HStack(spacing: Space.s) {
                    Image(systemName: SpaceRules.symbol(t.id)).foregroundStyle(p.accent).accessibilityHidden(true)
                    Text(name).appFont(16, .semibold).foregroundStyle(p.text)
                    Spacer()
                    if on { Text("On").font(.app(.caption)).foregroundStyle(p.accent) }
                }
                Text(SpaceRules.description(t.id)).font(.app(.subheadline)).foregroundStyle(p.muted)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 0)
                HStack(spacing: Space.s) {
                    if let config, on {
                        Button("Open") { model.openSpaceRequest = .space(config.id) }.primaryButton()
                            .accessibilityLabel("Open \(name)")
                        Button("Turn off") { model.attempt { _ = try model.workspace.disableSpace(config.id) } }
                            .accessibilityLabel("Turn off \(name)")
                    } else {
                        Button(config == nil ? "Turn on" : "Turn on again") {
                            model.attempt {
                                let c = try model.workspace.enableSpace(t.id)
                                model.openSpaceRequest = .space(c.id)
                            }
                        }
                        .primaryButton()
                        .accessibilityLabel("Turn on \(name)")
                        .accessibilityIdentifier("space-enable-\(t.id)")
                        if let config {
                            Button("Delete…", role: .destructive) { deleting = config }
                                .accessibilityLabel("Delete the \(name) Space")
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, minHeight: 120, alignment: .topLeading)
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("space-card-\(t.id)")
    }
}

extension View {
    /// "Delete My Life?" with what goes and what stays.
    func spaceDeleteDialog(_ deleting: Binding<SpaceConfig?>, deleted: @escaping () -> Void = {}) -> some View {
        modifier(SpaceDeleteDialog(deleting: deleting, deleted: deleted))
    }
}

struct SpaceDeleteDialog: ViewModifier {
    @Environment(AppModel.self) var model
    @Binding var deleting: SpaceConfig?
    let deleted: () -> Void
    func body(content: Content) -> some View {
        let name = deleting.map(SpaceRules.displayName) ?? ""
        content.confirmationDialog("Delete \(name)?", isPresented: Binding(get: { deleting != nil }, set: { if !$0 { deleting = nil } }), titleVisibility: .visible) {
            Button("Delete Space", role: .destructive) {
                if let d = deleting { model.workspace.deleteSpace(d.id); deleted() }
                deleting = nil
            }
            Button("Cancel", role: .cancel) { deleting = nil }
        } message: {
            if let d = deleting, SpaceRules.isPrivate(d) {
                // Final: a deleted Private Space is never issued again (backend ADR 0011).
                Text("Delete the private \(name) Space for good? It cannot be restored or set up again; its goals and reflections are deleted. Your tasks and tags stay in their lists, My Day and Planned. Export it first to keep a copy, or archive it instead.")
            } else {
                Text("Its goals, milestones, routines and reflections are deleted. Your tasks and tags stay in their lists, My Day and Planned. To keep everything, turn it off instead.")
            }
        }
    }
}

/// One Space: the first-open poster, then its dashboard.
public struct SpaceScreen: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    let spaceId: String
    @Binding var selection: String?
    let compact: Bool

    public init(spaceId: String, selection: Binding<String?>, compact: Bool) {
        self.spaceId = spaceId; _selection = selection; self.compact = compact
    }

    public var body: some View {
        if let config = model.spaceConfigs.first(where: { $0.id == spaceId }), config.isActive, SpaceRules.templateFor(config) == nil,
           SpaceRules.isPrivate(config) {
            PrivateReadOnlySpace(config: config, selection: $selection, compact: compact)
        } else if let config = model.spaceConfigs.first(where: { $0.id == spaceId }), config.isActive, SpaceRules.templateFor(config) != nil {
            if config.onboardingCompletedUtc == nil {
                SpacePoster(config: config, compact: compact)
            } else {
                SpaceDashboardView(config: config, selection: $selection, compact: compact)
            }
        } else {
            // Turned off or deleted (here or on another device): the catalogue.
            SpacesCatalogue(compact: compact)
        }
    }
}

/// The first-open poster: the Space's one or two lines and what it is for.
struct SpacePoster: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    let config: SpaceConfig
    let compact: Bool

    var body: some View {
        ScrollView {
            Card(radius: Radius.panel, padding: Space.xxl) {
                VStack(spacing: Space.l) {
                    Image(systemName: SpaceRules.symbol(config.template)).appFont(34, .light).foregroundStyle(p.accent).accessibilityHidden(true)
                    Text(SpaceRules.displayName(config)).appFont(compact ? 28 : 24, .bold).foregroundStyle(p.text).accessibilityAddTraits(.isHeader)
                    Text(SpaceRules.poster(config.template)).appFont(18, .medium).foregroundStyle(p.text).multilineTextAlignment(.center)
                    Text(SpaceRules.description(config.template)).font(.app(.subheadline)).foregroundStyle(p.muted).multilineTextAlignment(.center)
                        .fixedSize(horizontal: false, vertical: true)
                    Button("Get started") { model.attempt { try model.workspace.completeSpaceOnboarding(config.id) } }
                        .primaryButton()
                        .keyboardShortcut(.defaultAction)
                        .accessibilityLabel("Get started with \(SpaceRules.displayName(config))")
                        .accessibilityIdentifier("space-get-started")
                }
                .frame(maxWidth: 440)
                .frame(maxWidth: .infinity)
            }
            .padding(compact ? Space.screen : Space.xxl)
        }
    }
}

/// What a Space shows, by template (the same sections as Windows).
struct SpaceDashboardView: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    let config: SpaceConfig
    @Binding var selection: String?
    let compact: Bool
    @State private var year: Int?
    @State private var newTitle = ""
    @State private var newCategory: String?
    @State private var picking = false
    @State private var sheet: ItemSheet?
    @State private var carrying = false
    @State private var deleting: SpaceConfig?
    @State private var renaming = false
    @State private var renameText = ""
    @State private var exporting = false

    enum ItemSheet: Identifiable {
        case goal(String), reflection
        var id: String { if case .goal(let t) = self { return "goal-" + t }; return "reflection" }
    }

    var body: some View {
        let _ = model.revision
        if let dash = try? SpaceDashboard.compute(model.workspace, config, now: model.now, year: year) {
            content(dash)
        }
    }

    var name: String { SpaceRules.displayName(config) }

    static let privateNote = "Private: tasks here are not shown in notification previews, not counted in usage statistics and not used for suggestions."

    func content(_ dash: SpaceDashboard) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                header(dash)
                addBar(dash)
                tiles(dash)
                if let progress = dash.progress { progressBar(progress, done: dash.doneCount, total: dash.tasks.count) }
                if dash.isEmpty {
                    EmptyState(symbol: SpaceRules.symbol(config.template), title: "Nothing here yet", message: SpaceRules.emptyHint(config.template))
                        .frame(maxWidth: .infinity)
                }
                sections(dash)
                settings(dash)
            }
            .padding(.horizontal, compact ? Space.screen : Space.l)
            .padding(.vertical, Space.l)
        }
        .sheet(isPresented: $picking) {
            SpaceTaskPicker(config: config).environment(model).environment(\.palette, p).preferredColorScheme(model.theme.colorScheme)
        }
        .sheet(item: $sheet) { s in
            Group {
                switch s {
                case .goal(let type): SpaceGoalSheet(config: config, itemType: type, year: dash.year, myYear: dash.template.id == "my_year")
                case .reflection: SpaceReflectionSheet(config: config, year: dash.template.id == "my_year" ? dash.year : nil)
                }
            }
            .environment(model).environment(\.palette, p).preferredColorScheme(model.theme.colorScheme)
        }
        .sheet(isPresented: $carrying) {
            SpaceCarryOverSheet(config: config, year: dash.year).environment(model).environment(\.palette, p).preferredColorScheme(model.theme.colorScheme)
        }
        .spaceDeleteDialog($deleting) { model.openSpaceRequest = .spaces }
        // The owner of a Private Space takes a copy of its tasks: a to-do export that imports again; nothing leaves the Mac.
        .fileExporter(isPresented: $exporting, document: JSONFile(json: .object(model.workspace.exportSpace(config.id))), contentType: .json,
                      defaultFilename: SpaceDashboardView.exportName(config)) { _ in }
        .alert("Rename Space", isPresented: $renaming) {
            TextField("Name", text: $renameText)
            Button("Save") { model.attempt { _ = try model.workspace.renameSpace(config.id, renameText) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("Leave it empty to use “\(SpaceRules.templateName(config.template))”.") }
    }

    // MARK: Header, add bar, counts

    func header(_ dash: SpaceDashboard) -> some View {
        HStack(alignment: .firstTextBaseline) {
            VStack(alignment: .leading, spacing: 2) {
                Text(name).appFont(compact ? 28 : 22, .bold).foregroundStyle(p.text).accessibilityAddTraits(.isHeader)
                Text(SpaceRules.poster(config.template)).font(.app(.subheadline)).foregroundStyle(p.muted)
            }
            Spacer()
            if dash.template.id == "my_year" {
                HStack(spacing: Space.xs) {
                    IconButton("chevron.left", label: "Show \(dash.year - 1)") { year = dash.year - 1 }
                    Text(String(dash.year)).appFont(15, .semibold).foregroundStyle(p.text).monospacedDigit()
                    IconButton("chevron.right", label: "Show \(dash.year + 1)") { year = dash.year + 1 }
                }
            }
        }
    }

    func addBar(_ dash: SpaceDashboard) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            HStack(spacing: Space.s) {
                Image(systemName: "plus").foregroundStyle(p.accent).accessibilityHidden(true)
                TextField("Add a task to \(name)", text: $newTitle)
                    .textFieldStyle(.plain)
                    .onSubmit(addTask)
                    .accessibilityLabel("New task in \(name)")
                    .accessibilityIdentifier("space-composer")
                if !compact { categoryPicker(dash) }
                Button("Add", action: addTask).disabled(newTitle.trimmingCharacters(in: .whitespaces).isEmpty)
                    .accessibilityLabel("Add the task to \(name)")
            }
            .padding(.horizontal, Space.l)
            .frame(minHeight: 48)
            .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(p.raised))
            // On the iPhone the category menu gets its own row, so the task field keeps room for its placeholder
            // ("Add a task to Home" was cut to "Add a task…" on a 375-point screen).
            if compact { categoryPicker(dash) }
            Button("Add existing tasks…") { picking = true }
                .buttonStyle(.plain).foregroundStyle(p.accent)
                .accessibilityLabel("Add existing tasks to \(name)")
        }
    }

    /// The category of the next task added here; the template's categories, or nothing when it has none.
    @ViewBuilder func categoryPicker(_ dash: SpaceDashboard) -> some View {
        if !dash.template.categories.isEmpty {
            Picker("Category", selection: $newCategory) {
                Text("No category").tag(String?.none)
                ForEach(dash.template.categories, id: \.self) { Text(SpaceRules.categoryName($0)).tag(String?.some($0)) }
            }
            .labelsHidden()
            .pickerStyle(.menu)
            .fixedSize()
            .accessibilityLabel("Category")
        }
    }

    func addTask() {
        let title = newTitle
        guard !title.trimmingCharacters(in: .whitespaces).isEmpty else { return }
        model.attempt {
            let t = try model.workspace.addTask(toSpace: config.id, title: title, categoryKey: newCategory)
            model.trackTask(t.id, .taskCreated(.other))
            newTitle = ""
        }
    }

    func tiles(_ dash: SpaceDashboard) -> some View {
        HStack(spacing: Space.m) {
            ForEach(dash.metrics, id: \.label) { m in
                VStack(alignment: .leading, spacing: 2) {
                    Text("\(m.value)").appFont(22, .bold).foregroundStyle(m.label == "Overdue" && m.value > 0 ? p.overdue : p.text).monospacedDigit()
                    Text(m.label).font(.app(.caption)).foregroundStyle(p.muted)
                }
                .padding(Space.m)
                .frame(maxWidth: .infinity, alignment: .leading)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(p.raised))
                .accessibilityElement(children: .combine)
                .accessibilityLabel("\(m.label): \(m.value)")
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Space counts")
    }

    func progressBar(_ share: Double, done: Int, total: Int) -> some View {
        VStack(alignment: .leading, spacing: Space.xs) {
            ProgressView(value: share).tint(p.progress)
            Text("\(done) of \(total) tasks done").font(.app(.caption)).foregroundStyle(p.muted)
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Progress: \(done) of \(total) tasks done")
    }

    // MARK: Sections by template

    @ViewBuilder func sections(_ dash: SpaceDashboard) -> some View {
        let open = dash.tasks.filter { !$0.completed }
        let later = open.filter { t in !dash.upcoming.contains { $0.id == t.id } }
        switch dash.template.id {
        case "my_life":
            taskSection("Wishes and plans", open, pressureFree: true)
            bars("By category", dash.categories)
            taskSection("Fulfilled wishes", Array(dash.tasks.filter(\.completed).sorted { ($0.completedUtc ?? .distantPast) > ($1.completedUtc ?? .distantPast) }.prefix(10)), pressureFree: true)
            reflections(dash)
        case "goals":
            goals(dash, "Goals", type: SpaceRules.goal)
            taskSection("Next actions", open)
            bars("Completion by category", dash.categories)
            reflections(dash)
        case "home":
            taskSection("Coming up in the next 14 days", dash.upcoming)
            routines(dash)
            bars("Category completeness", dash.categories)
            taskSection("All open tasks", later)
        case "health":
            taskSection("Appointments and checks coming up", dash.upcoming)
            routines(dash)
            taskSection("Other open tasks", later)
            Text(SpaceDashboardView.privateNote).font(.app(.caption)).foregroundStyle(p.muted)
        case "family":
            taskSection("Coming up in the next 14 days", dash.upcoming)
            goals(dash, "Milestones", type: SpaceRules.milestone)
            routines(dash)
            bars("Shared task progress", dash.categories)
            taskSection("All open tasks", later)
        case "my_year":
            months(dash)
            goals(dash, "Plans and wishes for \(String(dash.year))", type: SpaceRules.goal)
            bars("Completeness by life category", dash.categories)
            taskSection("Important dates coming up", dash.upcoming)
            reflections(dash)
            Button("Carry unfinished plans into \(String(dash.year + 1))…") { carrying = true }
                .accessibilityLabel("Review unfinished plans of \(String(dash.year)) to carry into \(String(dash.year + 1))")
        case "todelora":
            Text("Only you can see this Space. " + SpaceDashboardView.privateNote).font(.app(.caption)).foregroundStyle(p.muted)
            taskSection("Coming up in the next 14 days", dash.upcoming)
            bars("By workstream", dash.categories)
            goals(dash, "Goals and milestones", type: SpaceRules.goal)
            taskSection("All open tasks", later)
            reflections(dash)
        default:
            taskSection("Coming up in the next 14 days", dash.upcoming)
            bars("By category", dash.categories)
            goals(dash, "Goals and milestones", type: SpaceRules.goal)
            taskSection("All open tasks", later)
        }
    }

    @ViewBuilder func taskSection(_ title: String, _ tasks: [TodoTask], pressureFree: Bool = false) -> some View {
        if !tasks.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader(title)
                ForEach(tasks) { t in
                    HStack(spacing: Space.xs) {
                        TaskRow(task: t, selected: selection == t.id) { selection = t.id }
                            .onTapGesture { selection = t.id }
                            .contextMenu { TaskMenu(task: t) }
                        IconButton("xmark", label: "Remove \(t.title) from \(name)") {
                            model.attempt { try model.workspace.removeTasks(fromSpace: config.id, [t.id]) }
                        }
                        .help("Remove from this Space (the task stays)")
                    }
                }
            }
            .accessibilityElement(children: .contain).accessibilityLabel(title)
        }
    }

    @ViewBuilder func bars(_ title: String, _ bars: [SpaceBar]) -> some View {
        if !bars.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader(title)
                ForEach(bars) { b in
                    VStack(alignment: .leading, spacing: 2) {
                        HStack {
                            Text(b.label).font(.app(.subheadline)).foregroundStyle(p.text)
                            Spacer()
                            Text("\(b.done) of \(b.total)").font(.app(.caption)).foregroundStyle(p.muted).monospacedDigit()
                        }
                        ProgressView(value: b.share).tint(p.progress)
                    }
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(b.label): \(b.done) of \(b.total) done")
                }
            }
        }
    }

    func months(_ dash: SpaceDashboard) -> some View {
        let most = max(1, dash.months.map(\.total).max() ?? 1)
        return VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Plans and dated tasks per month")
            HStack(alignment: .bottom, spacing: Space.xs) {
                ForEach(dash.months) { m in
                    VStack(spacing: 2) {
                        ZStack(alignment: .bottom) {
                            RoundedRectangle(cornerRadius: 3).fill(p.hover).frame(height: 60)
                            RoundedRectangle(cornerRadius: 3).fill(p.progress).frame(height: 60 * CGFloat(m.total) / CGFloat(most))
                        }
                        Text(m.label).font(.app(.caption)).foregroundStyle(p.muted).lineLimit(1).minimumScaleFactor(0.7)
                    }
                    .frame(maxWidth: .infinity)
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("\(m.label): \(m.total) planned, \(m.done) done")
                }
            }
        }
        .accessibilityElement(children: .contain).accessibilityLabel("Plans and dated tasks per month")
    }

    func goals(_ dash: SpaceDashboard, _ title: String, type: String) -> some View {
        let label = SpaceRules.itemTypeName(type).lowercased()
        return VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader(title)
            ForEach(dash.goals) { row in
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: Space.s) {
                        Button {
                            model.attempt { _ = try model.workspace.setSpaceItemAchieved(row.item.id, row.item.achievedUtc == nil) }
                        } label: {
                            Image(systemName: row.achieved ? "checkmark.seal.fill" : "seal").foregroundStyle(row.achieved ? p.task : p.muted)
                                .touchTarget()
                        }
                        .buttonStyle(.plain)
                        .accessibilityLabel((row.achieved ? "Achieved: " : "Mark achieved: ") + row.item.title)
                        VStack(alignment: .leading, spacing: 1) {
                            Text(row.item.title).foregroundStyle(p.text)
                            Text(goalDetail(row)).font(.app(.caption)).foregroundStyle(p.muted)
                        }
                        Spacer()
                        IconButton("trash", label: "Delete \(row.item.title)") { model.workspace.deleteSpaceItem(row.item.id) }
                            .help("Delete (linked tasks stay)")
                    }
                    if row.total > 0 { ProgressView(value: Double(row.done), total: Double(row.total)).tint(p.progress) }
                    ForEach(row.milestones) { m in
                        Text("· " + m.title).font(.app(.caption)).foregroundStyle(m.achievedUtc != nil ? p.muted : p.text).padding(.leading, Space.xl)
                    }
                }
                .padding(Space.m)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(p.raised))
            }
            Button("Add a \(label)…") { sheet = .goal(type) }
                .accessibilityLabel("Add a \(label) to \(name)")
        }
    }

    /// "Todelora-tasks.json": the Space's name with characters a file name cannot have replaced.
    static func exportName(_ config: SpaceConfig) -> String {
        let bad = CharacterSet(charactersIn: "/\\:*?\"<>|").union(.controlCharacters)
        let safe = String(SpaceRules.displayName(config).unicodeScalars.map { bad.contains($0) ? "-" : Character($0) }).trimmingCharacters(in: .whitespaces)
        return (safe.isEmpty ? "space" : safe) + "-tasks.json"
    }

    func goalDetail(_ row: SpaceGoalRow) -> String {
        var parts: [String] = []
        if let p = row.item.period, let m = p.month {
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("MMMM")
            f.timeZone = TimeZone(identifier: "UTC")
            parts.append(f.string(from: CalendarDate(year: p.year, month: m, day: 1).utcMidnightForUI))
        }
        if row.total > 0 { parts.append("\(row.done) of \(row.total) tasks done") }
        if row.achieved { parts.append("Achieved") }
        return parts.isEmpty ? SpaceRules.itemTypeName(row.item.itemType) : parts.joined(separator: " · ")
    }

    @ViewBuilder func routines(_ dash: SpaceDashboard) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("Routines")
            ForEach(dash.routines) { r in
                HStack(spacing: Space.s) {
                    Image(systemName: "repeat").foregroundStyle(p.muted).accessibilityHidden(true)
                    Text(r.task.title).foregroundStyle(p.text)
                    if let due = r.task.dueDate { Text(Format.relativeDay(due, today: model.today)).font(.app(.caption)).foregroundStyle(p.muted) }
                    Spacer()
                    IconButton("xmark", label: "Stop the routine \(r.task.title)") { model.workspace.deleteSpaceItem(r.item.id) }
                        .help("Stop treating it as a routine (the task stays)")
                }
            }
            let marked = Set(dash.routines.map(\.task.id))
            let repeating = dash.tasks.filter { $0.recurrence != nil && !$0.completed && !marked.contains($0.id) }
            if !repeating.isEmpty {
                Menu("Mark a repeating task as a routine") {
                    ForEach(repeating) { t in
                        Button(t.title) {
                            model.attempt { _ = try model.workspace.addSpaceItem(config.id, type: SpaceRules.routine) { $0.title = t.title; $0.taskIds = [t.id] } }
                        }
                    }
                }
                .fixedSize()
                .accessibilityLabel("Repeating task to mark as a routine")
            } else if dash.routines.isEmpty {
                Text("Repeating tasks in this Space can become routines.").font(.app(.caption)).foregroundStyle(p.muted)
            }
        }
    }

    func reflections(_ dash: SpaceDashboard) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader(dash.template.id == "my_year" ? "Memories and reflections" : "Reflections")
            ForEach(dash.reflections) { r in
                HStack(alignment: .top) {
                    Text(reflectionText(r)).foregroundStyle(p.text).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    IconButton("trash", label: "Delete this reflection") { model.workspace.deleteSpaceItem(r.id) }
                }
                .padding(Space.m)
                .background(RoundedRectangle(cornerRadius: Radius.card, style: .continuous).fill(p.raised))
            }
            Button("Write a reflection…") { sheet = .reflection }.accessibilityLabel("Write a reflection")
        }
    }

    func reflectionText(_ r: SpaceItem) -> String {
        var when = ""
        if let p = r.period, let m = p.month {
            let f = DateFormatter()
            f.setLocalizedDateFormatFromTemplate("MMMM yyyy")
            f.timeZone = TimeZone(identifier: "UTC")
            when = f.string(from: CalendarDate(year: p.year, month: m, day: 1).utcMidnightForUI) + ": "
        }
        let text = r.body ?? ""
        return when + (text.isEmpty ? r.title : text)
    }

    // MARK: This Space

    func settings(_ dash: SpaceDashboard) -> some View {
        VStack(alignment: .leading, spacing: Space.s) {
            SectionHeader("This Space")
            Toggle("Show progress (done out of all tasks)", isOn: Binding(get: { config.showProgress },
                                                                         set: { v in model.attempt { _ = try model.workspace.setSpaceShowProgress(config.id, v) } }))
            Toggle("Show in the navigation", isOn: Binding(get: { config.pinned },
                                                           set: { v in model.attempt { _ = try model.workspace.setSpacePinned(config.id, v) } }))
            HStack(spacing: Space.s) {
                Button("Rename…") { renameText = config.name ?? ""; renaming = true }.accessibilityLabel("Rename \(name)")
                if config.pinned {
                    let pinned = model.pinnedSpaces
                    let i = pinned.firstIndex { $0.id == config.id } ?? 0
                    Button("Move up") { model.workspace.moveSpace(config.id, by: -1) }.disabled(i == 0)
                        .accessibilityLabel("Move \(name) up in the navigation")
                    Button("Move down") { model.workspace.moveSpace(config.id, by: 1) }.disabled(i >= pinned.count - 1)
                        .accessibilityLabel("Move \(name) down in the navigation")
                }
            }
            if SpaceRules.isPrivate(config) {
                // A Private Space is the owner's to rename, archive, export and delete; never turned on from the catalogue.
                HStack(spacing: Space.s) {
                    Button("Archive") { model.attempt { try model.workspace.disableSpace(config.id); model.openSpaceRequest = .spaces } }
                        .accessibilityLabel("Archive \(name)")
                    Button("Export…") { exporting = true }.accessibilityLabel("Export the tasks of \(name)")
                    Button("Delete…", role: .destructive) { deleting = config }.accessibilityLabel("Delete the \(name) Space")
                }
                Text("Archiving hides it and keeps everything; restore it from Spaces. Deleting is final. Its tasks always stay in their lists.")
                    .font(.app(.caption)).foregroundStyle(p.muted)
            } else {
                HStack(spacing: Space.s) {
                    Button("Turn off") { model.attempt { try model.workspace.disableSpace(config.id); model.openSpaceRequest = .spaces } }
                        .accessibilityLabel("Turn off \(name)")
                    Button("Delete…", role: .destructive) { deleting = config }.accessibilityLabel("Delete the \(name) Space")
                }
                Text("Turning a Space off hides it and keeps everything. Its tasks always stay in their lists.")
                    .font(.app(.caption)).foregroundStyle(p.muted)
            }
        }
        .padding(.top, Space.l)
    }
}

extension CalendarDate {
    /// Midnight UTC of the date, for formatting month names.
    var utcMidnightForUI: Date {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC") ?? .current
        return c.date(from: DateComponents(year: year, month: month, day: day)) ?? Date()
    }
}

/// "Add tasks to Home": open tasks not in the Space yet; they stay where they are and are not copied.
struct SpaceTaskPicker: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let config: SpaceConfig
    @State private var chosen: Set<String> = []
    @State private var query = ""

    var body: some View {
        let inSpace = Set(model.tagLinks.filter { $0.tagId == config.tagId && $0.objectType == SpaceRules.taskObject }.map(\.objectRef))
        let candidates = model.tasks.filter { !$0.completed && !inSpace.contains($0.id) }
            .filter { query.isEmpty || $0.title.localizedCaseInsensitiveContains(query) }
            .sorted { $0.title.localizedCaseInsensitiveCompare($1.title) == .orderedAscending }
        NavigationStack {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("The tasks stay where they are and are not copied.").font(.app(.subheadline)).foregroundStyle(p.muted)
                TextField("Search tasks", text: $query).textFieldStyle(.roundedBorder)
                if candidates.isEmpty {
                    Text("Every open task is in this Space already.").foregroundStyle(p.muted)
                    Spacer()
                } else {
                    List(candidates) { t in
                        Toggle(isOn: Binding(get: { chosen.contains(t.id) }, set: { if $0 { chosen.insert(t.id) } else { chosen.remove(t.id) } })) {
                            VStack(alignment: .leading) {
                                Text(t.title)
                                Text(model.list(t.listId)?.name ?? "").font(.app(.caption)).foregroundStyle(p.muted)
                            }
                        }
                    }
                }
            }
            .padding(Space.l)
            .navigationTitle("Add tasks to \(SpaceRules.displayName(config))")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button(chosen.count > 1 ? "Add \(chosen.count) tasks" : "Add") {
                        model.attempt { try model.workspace.addTasks(toSpace: config.id, Array(chosen)) }
                        dismiss()
                    }
                    .disabled(chosen.isEmpty)
                }
            }
        }
        .macSheetFrame(minWidth: 460, minHeight: 520)
    }
}

/// "New goal" / "New milestone": a title, for My Year a month, and the tasks that take you there.
struct SpaceGoalSheet: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let config: SpaceConfig
    let itemType: String
    let year: Int
    let myYear: Bool
    @State private var title = ""
    @State private var month = 0
    @State private var linked: Set<String> = []

    var body: some View {
        let label = SpaceRules.itemTypeName(itemType)
        let tasks = model.workspace.tasks(inSpace: config.id).filter { !$0.completed }
        NavigationStack {
            Form {
                TextField("Title", text: $title)
                if myYear {
                    Picker("When in \(String(year))", selection: $month) {
                        Text("Whole year").tag(0)
                        ForEach(1...12, id: \.self) { m in Text(monthName(m)).tag(m) }
                    }
                }
                if !tasks.isEmpty {
                    Section("Tasks that take you there (optional)") {
                        ForEach(tasks) { t in
                            Toggle(t.title, isOn: Binding(get: { linked.contains(t.id) }, set: { if $0 { linked.insert(t.id) } else { linked.remove(t.id) } }))
                        }
                    }
                }
            }
            .formStyle(.grouped)
            .navigationTitle("New \(label.lowercased())")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Add") {
                        model.attempt {
                            try model.workspace.addSpaceItem(config.id, type: itemType) { item in
                                item.title = title
                                item.taskIds = Array(linked)
                                if myYear { item.period = SpacePeriod(year: year, month: month == 0 ? nil : month) }
                            }
                            dismiss()
                        }
                    }
                    .disabled(title.trimmingCharacters(in: .whitespaces).isEmpty)
                }
            }
        }
        .macSheetFrame(minWidth: 460, minHeight: 420)
    }

    func monthName(_ m: Int) -> String {
        let f = DateFormatter()
        f.setLocalizedDateFormatFromTemplate("MMMM")
        f.timeZone = TimeZone(identifier: "UTC")
        return f.string(from: CalendarDate(year: year, month: m, day: 1).utcMidnightForUI)
    }
}

/// "New reflection": kept for the person; never scored or analyzed.
struct SpaceReflectionSheet: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let config: SpaceConfig
    let year: Int?
    @State private var text = ""

    var body: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: Space.s) {
                Text("Kept for you. Todelora never scores or analyzes what you write.").font(.app(.subheadline)).foregroundStyle(p.muted)
                TextEditor(text: $text)
                    .frame(minHeight: 160)
                    .scrollContentBackground(.hidden)
                    .background(RoundedRectangle(cornerRadius: Radius.control).fill(p.raised))
                    .accessibilityLabel("Reflection")
            }
            .padding(Space.l)
            .navigationTitle("New reflection")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } }
                ToolbarItem(placement: .confirmationAction) {
                    Button("Save") {
                        model.attempt {
                            try model.workspace.addSpaceItem(config.id, type: SpaceRules.reflection) { item in
                                item.body = text.trimmingCharacters(in: .whitespacesAndNewlines)
                                if let year { item.period = SpacePeriod(year: year, month: CalendarDate(model.now, in: model.zone).year == year ? model.today.month : nil) }
                            }
                            dismiss()
                        }
                    }
                    .disabled(text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
        .macSheetFrame(minWidth: 480, minHeight: 360)
    }
}

/// My Year: carry the unfinished plans of a year into the next, after the person chose which.
struct SpaceCarryOverSheet: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    @Environment(\.dismiss) var dismiss
    let config: SpaceConfig
    let year: Int
    @State private var chosen: Set<String>?

    var body: some View {
        let candidates = model.workspace.carryOverCandidates(config.id, fromYear: year)
        let selected = chosen ?? Set(candidates.map(\.id))
        NavigationStack {
            VStack(alignment: .leading, spacing: Space.s) {
                if candidates.isEmpty {
                    Text("Nothing to carry over: every plan of \(String(year)) is done or carried already.").foregroundStyle(p.text)
                    Spacer()
                } else {
                    Text("Each plan you choose is added to \(String(year + 1)) with its open tasks. The \(String(year)) plans stay as they are, as history. No task is created or moved.")
                        .font(.app(.subheadline)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
                    List(candidates) { c in
                        Toggle(c.title, isOn: Binding(get: { selected.contains(c.id) },
                                                      set: { on in var s = selected; if on { s.insert(c.id) } else { s.remove(c.id) }; chosen = s }))
                    }
                }
            }
            .padding(Space.l)
            .navigationTitle("Carry into \(String(year + 1))")
            .toolbar {
                ToolbarItem(placement: .cancellationAction) { Button(candidates.isEmpty ? "Close" : "Cancel") { dismiss() } }
                if !candidates.isEmpty {
                    ToolbarItem(placement: .confirmationAction) {
                        Button("Carry over") {
                            model.attempt { _ = try model.workspace.carryOver(config.id, approved: candidates.map(\.id).filter(selected.contains)) }
                            dismiss()
                        }
                        .disabled(selected.isEmpty)
                    }
                }
            }
        }
        .macSheetFrame(minWidth: 480, minHeight: 420)
    }
}

/// A Private Space of a template this version does not know (BL-094): its name and tasks, read-only (no Space changes),
/// and it can still be deleted. Its tasks are ordinary tasks and open as usual.
struct PrivateReadOnlySpace: View {
    @Environment(\.palette) var p
    @Environment(AppModel.self) var model
    let config: SpaceConfig
    @Binding var selection: String?
    let compact: Bool
    @State private var deleting: SpaceConfig?

    var body: some View {
        let _ = model.revision
        let tasks = model.workspace.tasks(inSpace: config.id)
        let name = SpaceRules.displayName(config)
        ScrollView {
            VStack(alignment: .leading, spacing: Space.l) {
                Text(name).appFont(compact ? 28 : 22, .bold).foregroundStyle(p.text).accessibilityAddTraits(.isHeader)
                Text("Only you can see this Space. It comes from a newer version of Todelora, so it is read-only here; update the app to change it. " + SpaceDashboardView.privateNote)
                    .font(.app(.subheadline)).foregroundStyle(p.muted).fixedSize(horizontal: false, vertical: true)
                section("Open tasks", tasks.filter { !$0.completed })
                section("Done", Array(tasks.filter(\.completed).sorted { ($0.completedUtc ?? .distantPast) > ($1.completedUtc ?? .distantPast) }.prefix(10)))
                if tasks.isEmpty { Text("No tasks on this Mac yet.").foregroundStyle(p.muted) }
                Button("Delete…", role: .destructive) { deleting = config }.accessibilityLabel("Delete the \(name) Space")
            }
            .padding(.horizontal, compact ? Space.screen : Space.l)
            .padding(.vertical, Space.l)
        }
        .spaceDeleteDialog($deleting) { model.openSpaceRequest = .spaces }
    }

    @ViewBuilder func section(_ title: String, _ tasks: [TodoTask]) -> some View {
        if !tasks.isEmpty {
            VStack(alignment: .leading, spacing: Space.s) {
                SectionHeader(title)
                ForEach(tasks) { t in
                    TaskRow(task: t, selected: selection == t.id) { selection = t.id }
                        .onTapGesture { selection = t.id }
                }
            }
        }
    }
}
