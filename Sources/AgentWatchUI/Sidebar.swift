import AgentWatchCore
import SwiftUI

private extension WorkTask {
    // A lazy row that moves between sections must not keep its old status.
    var sidebarID: String { (isLive ? "live:" : isFinished ? "finished:" : "unconfirmed:") + id }
}

struct Sidebar: View {
    @Bindable var model: WatchModel
    @State private var showingSettings = false
    @State private var choosingProject = false
    @Binding var refreshSeconds: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Color.clear.frame(height: 54)
                .contentShape(Rectangle()).gesture(WindowDragGesture())
            projectMenu.padding(.horizontal, 15).padding(.bottom, 17)
            Button(action: model.selectAll) {
                HStack(spacing: 12) {
                    Image(systemName: "square.3.layers.3d")
                        .foregroundStyle(Palette.accent)
                        .font(.system(size: 18, weight: .medium)).frame(width: 19)
                    Text("All tasks").font(.system(size: 16, weight: .semibold))
                    Spacer()
                }
                .padding(.horizontal, 13).frame(height: 38)
            }
            .buttonStyle(RowStyle(selected: model.scope.task == nil, sidebar: true))
            .padding(.horizontal, 10)
            .accessibilityIdentifier("all-tasks")

            ScrollViewReader { proxy in
                ScrollView {
                    LazyVStack(alignment: .leading, spacing: 10) {
                        ForEach(model.live, id: \.sidebarID) { task in
                            SidebarTask(model: model, task: task).id(task.sidebarID)
                        }
                        if !model.dormant.isEmpty {
                            Text("Unconfirmed").font(.subheadline.weight(.semibold))
                                .foregroundStyle(.secondary).padding(.horizontal, 10).padding(.top, 4)
                            ForEach(model.dormant, id: \.sidebarID) { task in
                                SidebarTask(model: model, task: task).id(task.sidebarID)
                            }
                        }
                        if !model.finished.isEmpty {
                            section("Finished tasks", count: model.finished.count,
                                    unseen: model.finished.reduce(0) { $0 + (model.unseen[$1.id] ?? 0) },
                                    expanded: $model.showFinishedTasks)
                            if model.showFinishedTasks {
                                ForEach(model.finished, id: \.sidebarID) { task in
                                    SidebarTask(model: model, task: task).id(task.sidebarID)
                                }
                            }
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 10).padding(.vertical, 13)
                }
                .onChange(of: model.scope, initial: true) { before, after in
                    guard let task = model.task else { return }
                    if before.task != after.task || after.agent == nil {
                        proxy.scrollTo(task.sidebarID, anchor: .top)
                    }
                    if after.agent != nil { proxy.scrollTo(after) }
                }
            }

            Button {
                showingSettings.toggle()
            } label: {
                Label("Settings", systemImage: "gearshape")
                    .font(.system(size: 14)).padding(.horizontal, 10).frame(height: 34)
            }
            .buttonStyle(RowStyle())
            .padding(.horizontal, 10).padding(.vertical, 9)
            .popover(isPresented: $showingSettings, arrowEdge: .trailing) {
                SettingsPanel(model: model, seconds: $refreshSeconds)
            }
        }
        .background(Palette.sidebar)
    }

    private var projectMenu: some View {
        Button { choosingProject.toggle() } label: {
            HStack(spacing: 9) {
                Image(systemName: "folder").font(.system(size: 17)).foregroundStyle(Palette.subdued)
                Text(model.project?.name ?? "Select project")
                    .font(.system(size: 16, weight: .medium)).lineLimit(1).truncationMode(.middle)
                Spacer(minLength: 4)
                Image(systemName: "chevron.down").font(.system(size: 12, weight: .semibold)).foregroundStyle(Palette.subdued)
            }
            .foregroundStyle(.primary)
            .padding(.horizontal, 11).frame(height: 37)
            .background(Palette.surface.opacity(0.48), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.18)))
            .contentShape(Rectangle())
        }
        .buttonStyle(RowStyle())
        .popover(isPresented: $choosingProject, arrowEdge: .bottom) {
            ProjectPicker(projects: model.snapshot.projects, selected: model.project?.id) { id in
                choosingProject = false
                model.chooseProject(id)
            }
        }
        .disabled(model.snapshot.projects.isEmpty)
        .help(model.project?.folders.joined(separator: "\n") ?? "Select a Codex project")
        .accessibilityIdentifier("project-picker")
    }

    private func section(_ title: String, count: Int, unseen: Int, expanded: Binding<Bool>) -> some View {
        Button { expanded.wrappedValue.toggle() } label: {
            HStack(spacing: 8) {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.system(size: 12, weight: .bold)).frame(width: 14)
                Text(title).font(.system(size: 15, weight: .semibold))
                if !expanded.wrappedValue { UnseenBadge(count: unseen) }
                Spacer()
                Text(count, format: .number).monospacedDigit()
            }
            .padding(.horizontal, 9).frame(height: 34)
            .foregroundStyle(Palette.subdued)
        }
        .buttonStyle(RowStyle())
    }
}

private struct ProjectPicker: View {
    @State private var query = ""
    let projects: [Project]
    let selected: String?
    let choose: (String) -> Void
    private var filtered: [Project] {
        projects.filter { project in
            query.isEmpty || project.name.containsSearch(query) || project.folders.contains { $0.containsSearch(query) }
        }
    }

    var body: some View {
        VStack(spacing: 9) {
            TextField("Find a project", text: $query)
                .textFieldStyle(.roundedBorder)
                .onSubmit { if let first = filtered.first { choose(first.id) } }
            if filtered.isEmpty {
                Text("No matching projects").foregroundStyle(.secondary).padding()
            } else {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 1) {
                            ForEach(filtered) { project in
                                Button { choose(project.id) } label: {
                                    HStack(spacing: 8) {
                                        Image(systemName: "checkmark")
                                            .foregroundStyle(Palette.accent)
                                            .opacity(project.id == selected ? 1 : 0)
                                            .frame(width: 14)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(project.name).font(.system(size: 14, weight: .medium)).lineLimit(1)
                                            if let path = project.folders.first {
                                                Text(verbatim: (path as NSString).abbreviatingWithTildeInPath)
                                                    .font(.caption).foregroundStyle(.secondary)
                                                    .lineLimit(1).truncationMode(.middle)
                                            }
                                        }
                                        Spacer()
                                        Text(project.taskCount, format: .number).font(.callout).monospacedDigit()
                                            .foregroundStyle(.secondary).help("Tasks")
                                    }
                                    .padding(.horizontal, 7).frame(height: 43)
                                }
                                .buttonStyle(RowStyle(selected: project.id == selected))
                                .id(project.id)
                            }
                        }
                    }
                    .frame(height: min(360, CGFloat(filtered.count * 44)))
                    .onAppear { if let selected { proxy.scrollTo(selected, anchor: .center) } }
                }
            }
        }
        .padding(12).frame(width: 330)
    }
}

struct SidebarTeam {
    struct Row: Identifiable {
        let agent: Agent
        var id: String { agent.id }
        let indent: Int
        let parentArchived: Bool
    }

    let current: [Row]
    let finished: [Row]

    init(_ agents: [Agent]) {
        let byID = Dictionary(uniqueKeysWithValues: agents.map { ($0.id, $0) })
        // Keep a finished parent with its still-working branch. A flat
        // active-first sort would make a waiting parent follow its children.
        var visible = Set<String>()
        for agent in agents where !agent.state.isTerminal {
            var node: Agent? = agent
            while let current = node, visible.insert(current.id).inserted {
                node = current.parentID.flatMap { byID[$0] }
            }
        }
        var roots: [Agent] = []
        var children: [String: [Agent]] = [:]
        for agent in agents {
            if let parent = agent.parentID, byID[parent] != nil,
               visible.contains(parent) == visible.contains(agent.id) {
                children[parent, default: []].append(agent)
            } else {
                // Start a new branch at an archive gap or section boundary.
                roots.append(agent)
            }
        }
        var live: [Row] = []
        var done: [Row] = []
        var stack = roots.reversed().map { ($0, 0) }
        while let (agent, indent) = stack.popLast() {
            let row = Row(agent: agent, indent: indent,
                          parentArchived: agent.parentID.map { byID[$0] == nil } ?? false)
            if visible.contains(agent.id) { live.append(row) } else { done.append(row) }
            for child in (children[agent.id] ?? []).reversed() {
                stack.append((child, agent.isLead ? 0 : indent + 1))
            }
        }
        current = live
        finished = done
    }
}

private struct SidebarTask: View {
    @Bindable var model: WatchModel
    let task: WorkTask
    private var open: Bool { model.expanded.contains(task.id) }
    private var selected: Bool { model.scope.task == task.id && (model.agent == nil || !open) }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(alignment: .top, spacing: 0) {
                Button { model.toggleDisclosure(task) } label: {
                    Image(systemName: open ? "chevron.down" : "chevron.right")
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(Palette.subdued)
                        .frame(width: 30, height: 31)
                }
                .buttonStyle(RowStyle(radius: 6))
                .accessibilityLabel((open ? "Collapse " : "Expand ") + task.title)
                Button { model.selectTask(task) } label: {
                    VStack(alignment: .leading, spacing: 4) {
                        Text(task.title).font(.system(size: 15, weight: .semibold))
                            .lineLimit(2).multilineTextAlignment(.leading).fixedSize(horizontal: false, vertical: true)
                        if !open {
                            Text(task.isFinished ? task.updated.formatted(date: .abbreviated, time: .shortened) : task.statusLine)
                                .lineLimit(1).font(.system(size: 13)).foregroundStyle(Palette.subdued)
                        }
                    }
                    // Reserve the badge column so an arrival doesn't rewrap
                    // the title and move everything below the selected task.
                    .padding(.vertical, 6).padding(.trailing, 40)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .overlay(alignment: .topTrailing) {
                        UnseenBadge(count: model.unseen[task.id] ?? 0)
                            .padding(.trailing, 5).padding(.top, 6)
                    }
                }
                .buttonStyle(RowStyle())
                .help(task.title + " · " + task.statusLine)
                .accessibilityIdentifier("task-\(task.id)")
            }
            .background(selected ? Palette.selected : .clear, in: RoundedRectangle(cornerRadius: 8))

            if open {
                let team = SidebarTeam(task.agents)
                let running = team.current
                let done = team.finished
                ForEach(running) { agent in agentRow(agent) }
                if !done.isEmpty {
                    if done.count <= 3 && running.isEmpty {
                        ForEach(done) { agent in agentRow(agent) }
                    } else {
                        let showing = model.expandedFinishedAgents.contains(task.id)
                        Button {
                            if showing { model.expandedFinishedAgents.remove(task.id) }
                            else { model.expandedFinishedAgents.insert(task.id) }
                        } label: {
                            HStack(spacing: 6) {
                                Image(systemName: showing ? "chevron.down" : "chevron.right")
                                    .font(.system(size: 10, weight: .bold)).frame(width: 13)
                                Text("Finished · \(done.count)").font(.system(size: 13, weight: .medium))
                                Spacer()
                            }
                            .foregroundStyle(Palette.subdued).padding(.leading, 30).frame(height: 27)
                        }.buttonStyle(RowStyle())
                        if showing {
                            ForEach(done) { agent in agentRow(agent) }
                        }
                    }
                }
            }
        }
    }

    private func agentRow(_ row: SidebarTeam.Row) -> some View {
        let agent = row.agent
        let selected = model.scope.agent == agent.id && model.scope.task == task.id
        let tip = [agent.person.path, agent.nickname, row.parentArchived ? "Parent archived" : nil,
                   agent.state.rawValue, agent.focus]
            .compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: " · ")
        let timestamp = agent.lastActive.formatted(date: .complete, time: .standard)
        return Button { model.selectAgent(agent, in: task) } label: {
            HStack(spacing: 5) {
                StateMark(state: agent.state)
                if row.parentArchived {
                    Image(systemName: "archivebox").font(.caption).foregroundStyle(.secondary)
                        .accessibilityLabel("Parent archived")
                }
                Text(agent.person.name).fontWeight(.semibold).lineLimit(1)
                    .truncationMode(.middle).layoutPriority(1)
                Text("· " + agent.focus).lineLimit(1).foregroundStyle(Palette.subdued)
                    .frame(maxWidth: .infinity, alignment: .leading)
                Text(verbatim: AgentTimestamp.label(agent.lastActive))
                    .monospacedDigit().font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(Palette.subdued).lineLimit(1).minimumScaleFactor(0.85)
                    .frame(width: 54, alignment: .trailing).layoutPriority(2)
                    .accessibilityLabel("Last activity: \(timestamp)")
            }
            .font(.system(size: 14))
            .padding(.leading, 30 + CGFloat(min(row.indent, 3)) * 9)
            .padding(.trailing, 6).frame(height: 27)
        }
        .buttonStyle(RowStyle(selected: selected, radius: 7, sidebar: true))
        .id(WatchScope(task: task.id, agent: agent.id))
        .accessibilityIdentifier("agent-\(task.id)-\(agent.id)")
        .help(tip + "\nLast activity: " + timestamp)
    }
}

enum AgentTimestamp {
    static func label(_ time: Date, now: Date = .now, calendar: Calendar = .autoupdatingCurrent) -> String {
        if calendar.isDate(time, inSameDayAs: now) {
            let parts = calendar.dateComponents([.hour, .minute, .second], from: time)
            return String(format: "%02d:%02d:%02d", parts.hour ?? 0, parts.minute ?? 0, parts.second ?? 0)
        }
        return time.formatted(Date.FormatStyle(calendar: calendar, timeZone: calendar.timeZone).day().month(.abbreviated))
    }
}

private struct SettingsPanel: View {
    @Bindable var model: WatchModel
    @Binding var seconds: Int

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Label("Agent Watch", systemImage: "waveform.path.ecg").font(.title3.bold())
            Picker("Refresh every", selection: $seconds) {
                ForEach([1, 2, 5, 10], id: \.self) { Text("\($0) s").tag($0) }
            }
            HStack {
                Button("Refresh now") { model.refreshID += 1 }
                Spacer()
                if let date = model.lastRead {
                    Text(date, format: .dateTime.hour().minute().second()).monospacedDigit().foregroundStyle(.secondary)
                }
            }
            Divider()
            VStack(alignment: .leading, spacing: 5) {
                Toggle("Redact credentials in task titles", isOn: $model.redactTaskTitles)
                    .toggleStyle(.checkbox)
                    .accessibilityIdentifier("redact-task-titles")
                Text("Mask recognized credentials before shortening titles. Message masking stays on.")
                    .font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
            Divider()
            Label("Local · Read-only", systemImage: "lock").fontWeight(.semibold)
            Text("Status comes from the last recorded Codex turn. After 5 minutes without activity, an open turn is marked Quiet.")
            Text("Summaries use excerpts from readable updates on this Mac. A lock means only the participants and timing are available.")
        }
        .fixedSize(horizontal: false, vertical: true)
        .frame(width: 280).padding(20)
    }
}
