import Foundation

package struct Project: Identifiable, Equatable, Sendable {
    package let id: String
    package let name: String
    package let folders: [String]
    package var taskCount: Int = 0
    var lastActivity: Int64 = 0
}

package enum AgentState: String, CaseIterable, Sendable {
    case active = "Active"
    case waiting = "Waiting"
    case quiet = "Quiet"
    case unknown = "Unknown"
    case finished = "Finished"
    case interrupted = "Interrupted"
    case failed = "Failed"

    package var isTerminal: Bool { self == .finished || self == .interrupted || self == .failed }

    package var explanation: String {
        switch self {
        case .active: "The latest recorded turn is in progress, with recent activity."
        case .waiting: "The latest recorded action is waiting for input or another agent."
        case .quiet: "The last turn was in progress, but no recent activity confirms it is still running."
        case .unknown: "No current turn information is available."
        case .finished: "The latest turn finished. The conversation may resume."
        case .interrupted: "The latest turn was interrupted."
        case .failed: "The latest turn ended with an error."
        }
    }
}

/// Identity is the Codex thread ID, never a nickname, role or path. Paths such
/// as /root/qa are meaningful within a single task only.
package struct Participant: Identifiable, Equatable, Hashable, Sendable {
    package let id: String
    package let name: String
    package let path: String
}

package struct Agent: Identifiable, Equatable, Sendable {
    package let person: Participant
    package var id: String { person.id }
    package let parentID: String?
    package let nickname: String?
    package let state: AgentState
    package let lastActive: Date
    package let focus: String
    package let summary: String
    package let depth: Int
    package var isLead: Bool { parentID == nil }
}

package enum EventKind: String, CaseIterable, Sendable {
    case progress = "Update"
    case result = "Final reply"
    case board = "Board post"
    case direct = "Direct message"
    case assignment = "Assignment"

    package var filterTitle: String {
        switch self {
        case .board: "Board posts"
        case .result: "Results"
        case .progress: "Updates"
        case .direct: "Direct messages"
        case .assignment: "Assignments"
        }
    }

    package var explanation: String {
        switch self {
        case .result: "Final reply for this turn. For a subagent, the arrow points to its parent."
        case .progress: "Progress update during a turn."
        case .board: "Board post. Recipients are requested notifications, not read receipts."
        case .direct: "Direct contact or follow-up assignment. Text unavailable."
        case .assignment: "Assignment. Text unavailable."
        }
    }
}

package struct Activity: Identifiable, Equatable, Sendable {
    package let id: String
    package let date: Date
    package let kind: EventKind
    package let author: Participant
    /// For board posts this means explicitly requested notifications. Not a read receipt.
    package let targets: [Participant]
    package let channel: String?
    package let topicID: String?
    package let text: String?
    package let summary: String
    let sequence: Int64
    let fromEarlierRollout: Bool

    package var isPrivate: Bool { kind == .direct || kind == .assignment }
    package var targetNames: String { targets.map(\.name).joined(separator: ", ") }
    package var route: String {
        guard let first = targets.first else {
            if let channel, !channel.isEmpty { return "\(author.name) → #\(channel)" }
            return author.name
        }
        let suffix = targets.count == 1 ? "" : " +\(targets.count - 1)"
        return "\(author.name) → \(first.name)\(suffix)"
    }

    package func concerns(_ id: String) -> Bool {
        author.id == id || targets.contains { $0.id == id }
    }

    package func matches(_ query: String) -> Bool {
        guard !query.isEmpty else { return true }
        return author.name.containsSearch(query) || author.path.containsSearch(query) || targetNames.containsSearch(query)
            || targets.contains { $0.path.containsSearch(query) }
            || channel?.containsSearch(query) == true
            || (text != nil && summary.containsSearch(query)) || text?.containsSearch(query) == true
    }

    static func newestFirst(_ lhs: Self, _ rhs: Self) -> Bool {
        if lhs.date != rhs.date { return lhs.date > rhs.date }
        if lhs.sequence != rhs.sequence { return lhs.sequence > rhs.sequence }
        return lhs.id < rhs.id
    }
}

/// Adjacent private interactions collapse without destroying their direction,
/// time or individual selection. Never attach guessed text to one of these.
package struct ActivityGroup: Identifiable, Equatable, Sendable {
    package let first: Activity
    package private(set) var events: [Activity]
    package var id: String { first.id }

    package var isBidirectional: Bool {
        guard let peer = first.targets.first else { return false }
        return events.contains { $0.author.id == peer.id }
    }

    package var route: String {
        if let peer = first.targets.first, isBidirectional {
            return "\(first.author.name) ↔ \(peer.name)"
        }
        return first.route
    }

    package var label: String {
        events.count > 1 ? "\(events.count) direct messages" : first.kind.rawValue
    }

    package static func grouped(_ items: [Activity]) -> [Self] {
        var result: [Self] = []
        for item in items {
            if item.kind == .direct, let target = item.targets.first, item.targets.count == 1,
               let last = result.last?.events.last, last.kind == .direct, last.targets.count == 1,
               last.date.timeIntervalSince(item.date) <= 300,
               last.concerns(item.author.id), last.concerns(target.id) {
                result[result.count - 1].events.append(item)
            } else {
                result.append(Self(first: item, events: [item]))
            }
        }
        return result
    }
}

package struct WorkTask: Identifiable, Equatable, Sendable {
    package let id: String
    var titleValue: TaskTitle
    package var title: String { titleValue.text }
    package let updated: Date
    package let agents: [Agent]
    package let activities: [Activity]
    package let summary: String
    package struct HistoryWindow: Equatable, Sendable {
        let projectionID: String
        let low: Int64
        let originalLow: Int64?
        let hasEarlier: Bool
    }
    package let windows: [String: HistoryWindow]
    package var hasEarlier: Bool { windows.values.contains(where: \.hasEarlier) }

    /// Paging can coincide with new posts. Compare history ordinals per
    /// projection: a rotated rollout restarts at low ordinals, but isn't a page.
    package func earlierActivityIDs(than previous: [String: HistoryWindow]) -> [String] {
        guard previous != windows, !previous.isEmpty else { return [] }
        return activities.compactMap { event in
            guard event.kind != .board, let old = previous[event.author.id],
                  let current = windows[event.author.id] else { return nil }
            if event.fromEarlierRollout {
                if let low = old.originalLow, event.sequence >= low { return nil }
                return event.id
            }
            guard old.hasEarlier, current.projectionID == old.projectionID,
                  current.low < old.low, event.sequence < old.low else { return nil }
            return event.id
        }
    }

    package var activeCount: Int { agents.lazy.filter { $0.state == .active }.count }
    package var waitingCount: Int { agents.lazy.filter { $0.state == .waiting }.count }
    package var isLive: Bool { agents.contains { $0.state == .active || $0.state == .waiting } }
    package var isFinished: Bool { agents.allSatisfy { $0.state.isTerminal } }
    package var statusLine: String {
        var parts: [String] = []
        if activeCount > 0 { parts.append("\(activeCount) active") }
        if waitingCount > 0 { parts.append("\(waitingCount) waiting") }
        if !parts.isEmpty { return parts.joined(separator: " · ") }
        if !isFinished { return agents.contains { $0.state == .quiet } ? "Quiet" : "Status unavailable" }
        return agents.first(where: \.isLead)?.state.rawValue ?? "Finished"
    }

    package func matches(_ query: String) -> Bool {
        query.isEmpty || title.containsSearch(query) || summary.containsSearch(query)
            || agents.contains { $0.person.name.containsSearch(query) || $0.person.path.containsSearch(query)
                || $0.nickname?.containsSearch(query) == true || $0.focus.containsSearch(query) }
            || activities.contains { $0.matches(query) }
    }

    package func feed(for agent: String?, kinds: Set<EventKind> = [], search: String) -> [Activity] {
        activities.filter { activity in
            (agent.map(activity.concerns) ?? true)
            && (kinds.isEmpty || kinds.contains(activity.kind)) && activity.matches(search)
        }
    }
}

package struct WatchSnapshot: Equatable, Sendable {
    package var projects: [Project]
    package var projectID: String?
    package var tasks: [WorkTask]
    package var notices: [String]
    package var indexError: String? = nil
    package var historyIsCurrent = true
    package var boardIsCurrent = true
    package var project: Project? { projects.first { $0.id == projectID } }
    package static let empty = Self(projects: [], projectID: nil, tasks: [], notices: [])

    package mutating func maskTaskTitles() {
        for index in tasks.indices { tasks[index].titleValue.unmasked = nil }
    }
}

extension String {
    package func containsSearch(_ value: String) -> Bool {
        localizedStandardContains(value)
    }

    var trimmed: String { trimmingCharacters(in: .whitespacesAndNewlines) }
    var nonEmpty: String? { isEmpty ? nil : self }
    func clipped(_ max: Int) -> String {
        guard max > 0 else { return "" }
        guard let limit = index(startIndex, offsetBy: max, limitedBy: endIndex), limit != endIndex else { return self }
        let end = index(before: limit)
        let prefix = self[..<end]
        if let space = prefix.lastIndex(where: \.isWhitespace), prefix.distance(from: space, to: end) < max / 3 {
            return String(prefix[..<space]) + "…"
        }
        return String(prefix) + "…"
    }
}

extension Date {
    init(milliseconds: Int64) { self.init(timeIntervalSince1970: Double(milliseconds) / 1000) }
}
