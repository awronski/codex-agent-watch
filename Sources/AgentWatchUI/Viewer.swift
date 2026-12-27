import AgentWatchCore
import SwiftUI

package struct Viewer: View {
    @State private var model = WatchModel()
    @AppStorage("project") private var preferredProject: String?
    @AppStorage("selectedTask") private var preferredTask: String?
    @AppStorage("selectedAgent") private var preferredAgent: String?
    @AppStorage("pollSeconds") private var refreshSeconds = 2
    @AppStorage("hideEmptyMessages") private var hideEmptyMessages = true
    @AppStorage("redactTaskTitles") private var redactTaskTitles = true

    package init() {}

    package var body: some View {
        ViewerContents(model: model, refreshSeconds: $refreshSeconds)
            .focusedSceneValue(\.watchModel, model)
            .onAppear {
                model.hideEmptyMessages = hideEmptyMessages
                model.redactTaskTitles = redactTaskTitles
            }
            .onChange(of: model.hideEmptyMessages) { _, hidden in hideEmptyMessages = hidden }
            .onChange(of: model.redactTaskTitles) { _, enabled in redactTaskTitles = enabled }
            .task(id: model.refreshID) {
                let preferred = preferredProject.map {
                    WatchSelection(project: $0, scope: WatchScope(task: preferredTask, agent: preferredAgent))
                }
                await model.observe(preferred: preferred, seconds: refreshSeconds)
            }
            .onChange(of: model.selection) { _, selection in
                guard let selection else { return }
                preferredProject = selection.project
                preferredTask = selection.scope.task
                preferredAgent = selection.scope.agent
            }
            .onChange(of: refreshSeconds) { _, _ in model.refreshID += 1 }
    }
}

struct ViewerContents: View {
    @Bindable var model: WatchModel
    @Binding var refreshSeconds: Int
    @FocusState private var searchFocused: Bool

    var body: some View {
        GeometryReader { geometry in
            let sidebarWidth = min(305, max(237, geometry.size.width * 0.265))
            let panelWidth = min(455, max(335, geometry.size.width * 0.345))
            let inline = geometry.size.width - sidebarWidth - panelWidth > 440
            HStack(spacing: 0) {
                Sidebar(model: model, refreshSeconds: $refreshSeconds)
                    .frame(width: sidebarWidth)
                Divider()
                VStack(spacing: 0) {
                    toolbar
                    Divider()
                    if let error = model.error, model.project != nil {
                        notice(error + " Showing last known activity. Agent status unavailable.")
                    } else if model.project != nil, !model.snapshot.notices.isEmpty {
                        notice(model.snapshot.notices.joined(separator: " "))
                    }
                    HStack(spacing: 0) {
                        mainContent.frame(maxWidth: .infinity, maxHeight: .infinity)
                        if inline, let inspector = model.inspector, let task = model.task {
                            Divider()
                            Inspector(model: model, group: inspector, task: task)
                                .frame(width: panelWidth).id(inspector.id)
                        }
                    }
                    .overlay(alignment: .trailing) {
                        if !inline, let inspector = model.inspector, let task = model.task {
                            ZStack(alignment: .trailing) {
                                Color.black.opacity(0.08)
                                    .onTapGesture { model.inspector = nil }
                                Inspector(model: model, group: inspector, task: task)
                                    .frame(width: min(420, geometry.size.width - sidebarWidth - 70))
                                    .background(Palette.surface)
                                    .shadow(color: .black.opacity(0.13), radius: 10, x: -2)
                                    .id(inspector.id)
                            }
                            .clipped()
                        }
                    }
                }
                .background(Palette.surface)
            }
        }
        .tint(Palette.accent)
        .ignoresSafeArea(.container, edges: .top)
        .frame(minWidth: 850, minHeight: 550)
        .onChange(of: model.focusSearchID) { searchFocused = true }
        .onExitCommand { model.back() }
    }

    private var toolbar: some View {
        HStack(spacing: 21) {
            Text("Agent Watch").font(.system(size: 19, weight: .bold))
                .fixedSize().accessibilityAddTraits(.isHeader)
            HStack(spacing: 7) {
                Circle().fill(hasIssue ? Palette.amber : model.loading ? Color.secondary : Palette.green)
                    .frame(width: 10, height: 10)
                Text(status)
                    .font(.system(size: 15, weight: .medium))
            }
            .help(model.lastRead.map { "Last checked: " + $0.formatted(date: .omitted, time: .standard) } ?? "Reading Codex data")
            Spacer(minLength: 4)
            HStack(spacing: 6) {
                Image(systemName: "magnifyingglass").foregroundStyle(.secondary)
                TextField("Search", text: $model.search)
                    .textFieldStyle(.plain)
                    .focused($searchFocused)
                    .accessibilityIdentifier("activity-search")
                    .onExitCommand {
                        if model.search.isEmpty { searchFocused = false }
                        else { model.search = "" }
                    }
                if !model.search.isEmpty {
                    Button { model.search = "" } label: {
                        Image(systemName: "xmark.circle.fill").foregroundStyle(.secondary)
                    }.buttonStyle(.plain).accessibilityLabel("Clear search")
                }
            }
            .font(.system(size: 14)).padding(.horizontal, 10).frame(maxWidth: 255, minHeight: 30)
            .background(Color.primary.opacity(0.026), in: RoundedRectangle(cornerRadius: 8))
            .overlay(RoundedRectangle(cornerRadius: 8).strokeBorder(Color.primary.opacity(0.17)))
        }
        .padding(.horizontal, 22)
        .frame(height: 53)
        .background {
            Palette.surface.overlay(Color.primary.opacity(0.018))
                .contentShape(Rectangle()).gesture(WindowDragGesture())
        }
    }

    private var hasIssue: Bool { model.error != nil || !model.snapshot.notices.isEmpty }

    private var status: String {
        if model.error != nil { return "Offline" }
        if model.loading { return "Loading" }
        if model.project == nil, model.snapshot.projectID != nil { return "Unavailable" }
        return hasIssue ? "Partial" : "Live"
    }

    @ViewBuilder private var mainContent: some View {
        if model.loading {
            ProgressView("Reading Codex…").controlSize(.small)
        } else if let error = model.error, model.project == nil {
            ContentUnavailableView {
                Label("Codex data unavailable", systemImage: "externaldrive.badge.exclamationmark")
            } description: {
                Text(error + " Check the local Codex home and file access. No database will be created.")
            } actions: {
                Button("Retry") { model.refreshID += 1 }
            }
        } else if model.project == nil, model.snapshot.projectID != nil {
            ContentUnavailableView {
                Label("Project unavailable", systemImage: "folder.badge.questionmark")
            } description: {
                Text("Agent Watch will keep checking for your selected project. To switch, choose another project in the sidebar.")
            } actions: {
                Button("Retry now") { model.refreshID += 1 }
            }
        } else if model.project == nil {
            EmptyPanel(title: "No projects found", icon: "folder",
                       description: "Projects appear here as Codex records local conversations.")
        } else if let task = model.task {
            TaskView(model: model, task: task, agent: model.agent).id(model.scope)
        } else {
            Overview(model: model).id(model.project?.id)
        }
    }

    private func notice(_ text: String) -> some View {
        HStack {
            Image(systemName: "exclamationmark.triangle").foregroundStyle(.orange)
            Text(text).font(.callout).lineLimit(2)
            Spacer(minLength: 5)
            Button("Retry") { model.refreshID += 1 }
        }
        .padding(.vertical, 7).padding(.horizontal, 18).background(.orange.opacity(0.09))
    }
}
