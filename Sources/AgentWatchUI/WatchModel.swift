import AgentWatchCore
import Foundation
import Observation
import SwiftUI

struct WatchScope: Hashable {
    var task: String?
    var agent: String?
}

struct WatchSelection: Equatable {
    let project: String
    var scope = WatchScope()
}

/// A session-local baseline for one project. Only discovery of a task or
/// agent uses a clock; subsequent reads reconcile IDs, not message bodies.
private struct ActivityVisits {
    /// Remember whether a message was already unread before its author
    /// disappeared. Reappearing is neither a new delivery nor a visit.
    private struct Messages {
        private enum Status { case seen, unread }
        private var status: [String: Status] = [:]

        mutating func visit(_ task: WorkTask) {
            for event in task.activities where event.text != nil { status[event.id] = .seen }
        }

        mutating func count(in task: WorkTask, earlier: [String], baseline: (Activity) -> Bool) -> Int {
            let paged = Set(earlier)
            var count = 0
            for event in task.activities where event.text != nil {
                if status[event.id] == nil {
                    status[event.id] = paged.contains(event.id) || baseline(event) ? .seen : .unread
                }
                if status[event.id] == .unread { count += 1 }
            }
            return count
        }
    }

    private var messages: [String: Messages] = [:]
    private var loadedHistory = false
    private var loadedBoard = false
    var lastPoll: Date?
    private var windows: [String: [String: WorkTask.HistoryWindow]] = [:]
    private var pendingHistory: [String: [String: Date]] = [:]
    private var pendingBoard: [String: Date] = [:]

    mutating func visit(_ task: WorkTask) {
        messages[task.id, default: Messages()].visit(task)
    }

    mutating func reconcile(_ next: WatchSnapshot, viewing: String?) -> (counts: [String: Int], earlierInView: [String]) {
        let firstHistory = !loadedHistory && next.historyIsCurrent
        let firstBoard = !loadedBoard && next.boardIsCurrent
        loadedHistory = loadedHistory || next.historyIsCurrent
        loadedBoard = loadedBoard || next.boardIsCurrent
        var result: [String: Int] = [:]
        var earlierInView: [String] = []
        for task in next.tasks {
            // An archived child can reappear independently of the task. Only
            // baseline that agent's backlog, never its already visible posts.
            let prior = windows[task.id] ?? [:]
            var historyBefore = pendingHistory[task.id] ?? [:]
            if let lastPoll {
                for agent in task.agents where prior[agent.id] == nil && historyBefore[agent.id] == nil {
                    historyBefore[agent.id] = lastPoll
                }
            }
            let boardBefore = pendingBoard[task.id] ?? (messages[task.id] == nil ? lastPoll : nil)
            if let boardBefore { pendingBoard[task.id] = next.boardIsCurrent ? nil : boardBefore }
            // Keep only the last confirmed bounds across an outage. The cached
            // messages may expire before a requested page becomes available.
            let earlier = next.historyIsCurrent ? task.earlierActivityIDs(than: prior) : []
            if next.historyIsCurrent {
                pendingHistory[task.id] = nil
                windows[task.id] = task.windows
            } else {
                // The thread index can still confirm an archive while the
                // history source is busy. Keep bounds only for present agents.
                let members = Set(task.agents.map(\.id))
                windows[task.id] = prior.filter { members.contains($0.key) }
                pendingHistory[task.id] = historyBefore.filter { members.contains($0.key) }
            }
            if viewing == task.id { earlierInView = earlier }
            if viewing == task.id || (firstHistory && firstBoard) {
                visit(task)
                continue
            }
            // If a source was unavailable at launch, don't badge its entire
            // history as new when it first becomes readable.
            let count = messages[task.id, default: Messages()].count(in: task, earlier: earlier) { event in
                if event.kind == .board { return firstBoard || event.date < (boardBefore ?? .distantPast) }
                return firstHistory || event.date < (historyBefore[event.author.id] ?? .distantPast)
            }
            if count > 0 { result[task.id] = count }
        }
        return (result, earlierInView)
    }
}

/// Pause arrivals, never edits. Store only IDs so a withdrawal removes its
/// body immediately, and a restored item can return to its original position.
struct HeldFeed {
    private var ids: Set<String>

    init(_ items: [Activity]) { ids = Set(items.map(\.id)) }

    mutating func includeEarlier(_ earlier: [String]) { ids.formUnion(earlier) }

    func rows(in latest: [Activity]) -> [Activity]? {
        let retained = latest.filter { ids.contains($0.id) }
        return retained.isEmpty ? nil : retained
    }
}

struct DisplayedFeed {
    var groups: [ActivityGroup] = []
    var emptyCount = 0
    var hasNew = false

    func group(containing id: String) -> ActivityGroup? {
        groups.first { group in group.events.contains { $0.id == id } }
    }
}

@MainActor @Observable
final class WatchModel {
    private(set) var snapshot: WatchSnapshot = .empty
    private(set) var scope = WatchScope()
    private(set) var error: String?
    private(set) var loading = true
    private(set) var lastRead: Date?
    private(set) var unseen: [String: Int] = [:]
    @ObservationIgnored private var visits: [String: ActivityVisits] = [:]
    private(set) var expanded = Set<String>()
    var expandedFinishedAgents = Set<String>()
    var showFinishedTasks = false
    var showOriginals = false
    private var searchText = ""
    var search: String {
        get { searchText }
        set {
            let previous = query
            searchText = newValue
            if query != previous { refreshFeed(filtersChanged: true) }
        }
    }
    /// An empty selection means All, including activity that arrives later.
    private(set) var messageTypes: Set<EventKind> = []
    var hideEmptyMessages = true {
        didSet { if oldValue != hideEmptyMessages { refreshFeed(filtersChanged: true) } }
    }
    var redactTaskTitles = true {
        didSet {
            guard oldValue != redactTaskTitles else { return }
            if redactTaskTitles { snapshot.maskTaskTitles() }
            refreshID += 1
        }
    }
    var activeOnly = false
    private(set) var feed = DisplayedFeed()
    private(set) var scrollRevision = 0
    private var inspectedID: String?
    @ObservationIgnored private var held: HeldFeed?
    @ObservationIgnored private var awayFromTop = false

    // Filters and revisions can split or merge adjacent contacts. Remember
    // the clicked event, but always show its group from the actual list.
    var inspector: ActivityGroup? {
        get { inspectedID.flatMap(feed.group(containing:)) }
        set {
            if let id = newValue?.id, feed.group(containing: id) != nil {
                inspectedID = id
            } else {
                inspectedID = nil
            }
            updateHold()
        }
    }
    var refreshID = 0
    var focusSearchID = 0
    private(set) var pages: [String: Int] = [:]
    private(set) var moreInProgress = false

    @ObservationIgnored private let reader: CodexReader
    @ObservationIgnored private var pendingSelection: WatchSelection?
    @ObservationIgnored private var taskOrder: [String] = []

    init(reader: CodexReader = CodexReader()) { self.reader = reader }

    var project: Project? { snapshot.project }
    var selection: WatchSelection? { project.map { WatchSelection(project: $0.id, scope: scope) } }
    var task: WorkTask? { snapshot.tasks.first { $0.id == scope.task } }
    var agent: Agent? { task?.agents.first { $0.id == scope.agent } }
    var tasks: [WorkTask] {
        let lookup = Dictionary(uniqueKeysWithValues: snapshot.tasks.map { ($0.id, $0) })
        return taskOrder.compactMap { lookup[$0] }
    }
    var query: String { search.trimmingCharacters(in: .whitespacesAndNewlines) }
    var isFiltering: Bool { !query.isEmpty || !messageTypes.isEmpty || activeOnly }
    var live: [WorkTask] { tasks.filter(\.isLive) }
    var dormant: [WorkTask] { tasks.filter { !$0.isLive && !$0.isFinished } }
    var finished: [WorkTask] { tasks.filter(\.isFinished) }

    func observe(preferred: WatchSelection?, seconds: Int) async {
        var firstPass = true
        let request = refreshID
        while !Task.isCancelled && request == refreshID {
            await refresh(preferred: preferred, force: firstPass)
            guard !Task.isCancelled, request == refreshID else { return }
            firstPass = false
            do {
                try await Task.sleep(for: .seconds(max(1, seconds)), tolerance: .milliseconds(100))
            } catch { return }
        }
    }

    func refresh(preferred: WatchSelection? = nil, now: Date = .now, force: Bool = false) async {
        let request = refreshID
        if pendingSelection == nil, snapshot.projectID == nil { pendingSelection = preferred }
        let id = pendingSelection?.project ?? snapshot.projectID
        do {
            let next = try await reader.snapshot(projectID: id, pages: pages, now: now, force: force,
                                                  redactTaskTitles: redactTaskTitles)
            guard !Task.isCancelled, request == refreshID else { return }
            accept(next)
            if next.indexError == nil {
                lastRead = now
                // Polls with no visual changes still advance this project's baseline.
                if let id = next.project?.id { visits[id, default: ActivityVisits()].lastPoll = now }
            }
        } catch is CancellationError {
            return
        } catch {
            guard !Task.isCancelled, request == refreshID else { return }
            // A hard failure or an expired fallback must not freeze the last
            // team on screen. Keep only the intended location for recovery.
            let retry = pendingSelection ?? selection ?? id.map { WatchSelection(project: $0) }
            accept(.empty)
            pendingSelection = retry
            self.error = error.localizedDescription
            lastRead = nil
        }
    }

    func accept(_ next: WatchSnapshot) {
        let restoring = pendingSelection
        // A temporarily missing project is not a request to go to All tasks.
        // Keep only the selection IDs and validate them when that project returns.
        if next.project == nil, let saved = restoring ?? selection, saved.project == next.projectID {
            pendingSelection = saved
        } else {
            pendingSelection = nil
        }
        error = next.indexError
        loading = false
        moreInProgress = false
        guard next != snapshot else { return }
        let switching = snapshot.projectID != next.projectID || snapshot.project?.id != next.project?.id
        let previousTask = task
        if let id = next.project?.id {
            let changes = visits[id, default: ActivityVisits()].reconcile(next, viewing: switching ? nil : scope.task)
            held?.includeEarlier(changes.earlierInView)
            if changes.counts != unseen { unseen = changes.counts }
        } else {
            unseen = [:]
        }
        snapshot = next
        if switching {
            selectAll()
            taskOrder = next.tasks.map(\.id)
            let current = next.tasks.filter(\.isLive)
            // Compact when several large teams are active. Disclosure controls
            // remain independent of which task is selected.
            expanded = current.reduce(0, { $0 + $1.agents.filter { !$0.state.isTerminal }.count }) <= 12
                ? Set(current.map(\.id)) : Set(current.prefix(1).map(\.id))
            expandedFinishedAgents = []
            showFinishedTasks = current.isEmpty
            // Resolve the saved IDs once against this project and this task.
            // An agent with a matching name or path is not a substitute.
            if let restoring, restoring.project == next.project?.id,
               let task = next.tasks.first(where: { $0.id == restoring.scope.task }) {
                if let agent = task.agents.first(where: { $0.id == restoring.scope.agent }) {
                    selectAgent(agent, in: task)
                } else {
                    selectTask(task)
                }
            }
        } else {
            let remaining = Set(next.tasks.map(\.id))
            taskOrder.removeAll { !remaining.contains($0) }
            let old = Set(taskOrder)
            // Insert each newly discovered batch newest-first. Keep previously
            // visible tasks in place when only their activity changes.
            taskOrder.insert(contentsOf: next.tasks.map(\.id).filter { !old.contains($0) }, at: 0)
            expanded.formIntersection(remaining)
            expandedFinishedAgents.formIntersection(remaining)
            if scope.task != nil && task == nil {
                selectAll()
            } else if scope.agent != nil && agent == nil, let task {
                selectTask(task)
            } else if task != nil {
                refreshFeed()
            }
            if let task, task.isFinished && previousTask?.isFinished != true {
                showFinishedTasks = true
            }
            if let agent, let task { revealIfFinished(agent, in: task) }
        }
    }

    func chooseProject(_ id: String) {
        guard id != project?.id else { return }
        pendingSelection = WatchSelection(project: id)
        selectAll()
        unseen = [:]
        pages = [:]
        loading = true
        error = nil
        lastRead = nil
        snapshot = .empty
        refreshID += 1
    }

    private func select(_ newScope: WatchScope) {
        scope = newScope
        if let project, let task {
            visits[project.id, default: ActivityVisits()].visit(task)
            unseen[task.id] = nil
        }
        inspectedID = nil
        awayFromTop = false
        held = nil
        clearFilters()
    }

    func selectAll() { select(WatchScope()) }

    func selectTask(_ task: WorkTask, agent: Agent? = nil) {
        select(WatchScope(task: task.id, agent: agent?.id))
        expanded = [task.id]
        if task.isFinished { showFinishedTasks = true }
    }

    func selectAgent(_ person: Agent, in task: WorkTask) {
        selectTask(task, agent: person)
        revealIfFinished(person, in: task)
    }

    private func revealIfFinished(_ person: Agent, in task: WorkTask) {
        // A terminal parent may still be visible above its working children.
        guard person.state.isTerminal, !expandedFinishedAgents.contains(task.id),
              SidebarTeam(task.agents).finished.contains(where: { $0.id == person.id }) else { return }
        expandedFinishedAgents.insert(task.id)
    }

    func follow(_ participant: Participant, in taskID: String) {
        // Resolve again at click time: the sender may have disappeared
        // between rendering the row and receiving the click.
        guard let task, task.id == taskID,
              let agent = task.agents.first(where: { $0.id == participant.id }) else { return }
        selectAgent(agent, in: task)
    }

    func toggleDisclosure(_ task: WorkTask) {
        if expanded.contains(task.id) { expanded.remove(task.id) }
        else { expanded.insert(task.id) }
    }

    func clearFilters() {
        searchText = ""
        messageTypes.removeAll()
        activeOnly = false
        refreshFeed(filtersChanged: true)
    }

    func filterActivity(_ type: EventKind?) {
        let previous = messageTypes
        if let type {
            if !messageTypes.insert(type).inserted { messageTypes.remove(type) }
            if messageTypes.count == EventKind.allCases.count { messageTypes.removeAll() }
        } else {
            messageTypes.removeAll()
        }
        if previous != messageTypes { refreshFeed(filtersChanged: true) }
    }

    /// This is a display preference independent of search, task and activity
    /// type. Hidden contacts are still in the source snapshot.
    func activity(in task: WorkTask, agent: Agent?) -> (visible: [Activity], emptyCount: Int) {
        let matches = task.feed(for: agent?.id, kinds: messageTypes, search: query)
        let readable = matches.filter { $0.text != nil }
        return (hideEmptyMessages ? readable : matches, matches.count - readable.count)
    }

    func relatedPosts(to event: Activity, in task: WorkTask) -> [Activity] {
        guard task.id == scope.task, let topicID = event.topicID else { return [] }
        return feed.groups.lazy.map(\.first).filter { $0.topicID == topicID && $0.id != event.id }
    }

    func setAwayFromTop(_ away: Bool) {
        awayFromTop = away
        updateHold()
    }

    private var shouldHold: Bool { inspectedID != nil || awayFromTop }

    private func updateHold() {
        if shouldHold {
            // Hold the whole task, not just the current filter. A compatible
            // filter can reveal older rows without admitting pending arrivals.
            if held == nil, let task { held = HeldFeed(task.activities) }
        } else {
            held = nil
            if feed.hasNew { refreshFeed() }
        }
    }

    func catchUp() {
        held = nil
        awayFromTop = false
        scrollRevision += 1
        refreshFeed()
    }

    private func refreshFeed(filtersChanged: Bool = false) {
        guard let task else {
            feed = DisplayedFeed()
            return
        }
        let result = activity(in: task, agent: agent)
        if let inspectedID, !result.visible.contains(where: { $0.id == inspectedID }) {
            self.inspectedID = nil
        }
        if filtersChanged && inspectedID == nil {
            awayFromTop = false
            scrollRevision += 1
        }
        if !shouldHold { held = nil }
        let retained = held?.rows(in: result.visible)
        let displayed = retained ?? result.visible
        if retained == nil && shouldHold {
            held = HeldFeed(task.activities)
        }
        feed = DisplayedFeed(groups: ActivityGroup.grouped(displayed), emptyCount: result.emptyCount,
                             hasNew: displayed.count < result.visible.count)
    }

    func earlier() {
        guard let id = scope.task, !moreInProgress else { return }
        moreInProgress = true
        pages[id, default: 0] += 1
        refreshID += 1
    }

    func back() {
        if inspector != nil { inspector = nil }
        else if isFiltering { clearFilters() }
        else if scope.agent != nil, let task { selectTask(task) }
        else if scope.task != nil { selectAll() }
    }
}

private struct WatchFocus: FocusedValueKey { typealias Value = WatchModel }

extension FocusedValues {
    var watchModel: WatchModel? {
        get { self[WatchFocus.self] }
        set { self[WatchFocus.self] = newValue }
    }
}

package struct ViewerCommands: Commands {
    @FocusedValue(\.watchModel) private var model
    package init() {}
    package var body: some Commands {
        CommandMenu("Activity") {
            Button("Find…") { model?.focusSearchID += 1 }.keyboardShortcut("f")
            Button("Refresh") { model?.refreshID += 1 }.keyboardShortcut("r")
            Divider()
            Button("All Tasks") { model?.selectAll() }.keyboardShortcut("0")
            Button("Back") { model?.back() }.keyboardShortcut("[")
            Button(model?.showOriginals == true ? "Show Summaries" : "Show Originals") {
                model?.showOriginals.toggle()
            }
            .keyboardShortcut("o", modifiers: [.command, .shift])
            .disabled(model?.task == nil)
        }
    }
}
