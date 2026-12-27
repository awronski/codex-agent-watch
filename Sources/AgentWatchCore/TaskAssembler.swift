import Foundation

struct BoardPost: Sendable {
    let id: String
    let topic: String?
    let channel: String?
    let senderID: String
    let author: String
    let date: Date
    let notifications: [String]
    let body: String
    let brief: String
    let seq: Int64
}

struct BoardReader {
    private let database: ReadOnlyDatabase

    init(_ db: ReadOnlyDatabase) throws {
        database = db
        try db.requireTable("posts", columns: ["seq", "board", "id", "root", "channel", "timestamp", "author", "payload", "request", "request_id"])
        // An unreadable deletion list is not evidence that every board is visible.
        try db.requireTable("deleted_boards", columns: ["board"])
    }

    func posts(in tree: TaskTree) throws -> [BoardPost] {
        let key: ReadOnlyDatabase.Parameter = .text(tree.id)
        var hidden = false
        try database.query("SELECT 1 FROM deleted_boards WHERE board=?", [key]) { _ in hidden = true }
        guard !hidden else { return [] }
        // seq orders posts, but isn't a revision. An edit or withdrawal can
        // leave both the count and last seq unchanged.
        var result: [BoardPost] = []
        try database.query("""
            SELECT seq,id,root,channel,author,timestamp,request_id,
                   CASE WHEN json_valid(payload) THEN json_extract(payload,'$.text') END,
                   CASE WHEN json_valid(request) THEN json_extract(request,'$.agents_to_notify') END
            FROM posts WHERE board=? ORDER BY seq
            """, [key]) { row in
            guard let body = DisplayText.publicBody(row.text(7)) else { return }
            let recipients = (try? JSONDecoder().decode([String].self, from: Data(row.text(8).utf8))) ?? []
            let sender = String(row.text(6).prefix(while: { $0 != ":" }))
            result.append(BoardPost(
                id: row.text(1), topic: row.value(2)?.trimmed.nonEmpty,
                channel: row.value(3)?.trimmed.nonEmpty.map(DisplayText.safe), senderID: sender,
                author: row.text(4), date: Date(timeIntervalSince1970: Double(row.number(5)) / 1_000_000),
                notifications: recipients, body: body, brief: Summary.brief(body), seq: row.number(0)
            ))
        }
        return result
    }
}

struct TaskAssembler {
    let tree: TaskTree
    private let byID: [String: Participant]
    private let byPath: [String: [Participant]]

    init(_ tree: TaskTree) {
        self.tree = tree
        let people = tree.members.map(\.person)
        byID = Dictionary(uniqueKeysWithValues: people.map { ($0.id, $0) })
        byPath = Dictionary(grouping: people.filter { !$0.path.isEmpty }, by: \.path)
    }

    /// Only unambiguous references in this tree resolve to actual agents. An
    /// unresolved ID still identifies a contact, even without a display path.
    private func participant(_ id: String? = nil, path: String?) -> Participant? {
        if let id, let person = byID[id] { return person }
        guard let path, !path.isEmpty else {
            guard let id, !id.isEmpty else { return nil }
            return Participant(id: "unresolved:\(tree.id):id:\(id)", name: "Agent (unverified)", path: "")
        }
        let full = path.hasPrefix("/") ? path : "/root/" + path
        if let people = byPath[full], people.count == 1, id?.nonEmpty == nil { return people[0] }
        let displayPath = DisplayText.safe(full)
        let label = displayPath.split(separator: "/").last.map(String.init) ?? "Agent"
        let identity = id?.nonEmpty.map { "id:" + $0 } ?? "path:" + full
        return Participant(id: "unresolved:\(tree.id):\(identity)",
                           name: ThreadInfo.displayName(label) + " (unverified)", path: displayPath)
    }

    func make(history: [String: ThreadHistory], posts: [BoardPost], now: Date, historyIsCurrent: Bool) -> WorkTask {
        var activities: [Activity] = []
        var windows: [String: WorkTask.HistoryWindow] = [:]
        for post in posts {
            guard let author = participant(post.senderID.nonEmpty, path: post.author) else { continue }
            let notified = post.notifications.compactMap { participant(path: $0) }
            activities.append(Activity(id: "board:\(tree.id):\(post.id)", date: post.date, kind: .board,
                                       author: author, targets: notified, channel: post.channel,
                                       topicID: post.topic, text: post.body, summary: post.brief, sequence: post.seq,
                                       fromEarlierRollout: false))
        }
        for member in tree.members {
            guard let journal = history[member.id], let author = byID[member.id] else { continue }
            if let projection = journal.projectionID {
                windows[member.id] = .init(projectionID: projection, low: journal.low,
                                           originalLow: journal.originalLow, hasEarlier: journal.hasEarlier)
            }
            for item in journal.records {
                var targets: [Participant] = []
                if item.kind == .result, let parent = member.parentID, let receiver = participant(parent, path: nil) {
                    targets = [receiver]
                } else if item.kind == .direct || item.kind == .assignment {
                    var seen: Set<String> = [author.id]
                    targets = item.recipients.compactMap { recipient in
                        guard let peer = participant(recipient.id, path: recipient.path),
                              seen.insert(peer.id).inserted else { return nil }
                        return peer
                    }
                    guard !targets.isEmpty else { continue }
                }
                activities.append(Activity(id: item.id, date: item.date, kind: item.kind, author: author,
                                           targets: targets, channel: nil, topicID: nil, text: item.body,
                                           summary: item.summary, sequence: item.ordinal,
                                           fromEarlierRollout: item.fromEarlierRollout))
            }
        }
        activities.sort(by: Activity.newestFirst)
        var latestByAuthor: [String: Activity] = [:]
        var earlierByAuthor: [String: String] = [:]
        // Loading an older rollout must never revive a quiet agent, replace
        // its latest work or move the task to the top of the project.
        for event in activities where event.text != nil && latestByAuthor[event.author.id] == nil {
            if event.fromEarlierRollout {
                if earlierByAuthor[event.author.id] == nil { earlierByAuthor[event.author.id] = event.summary }
            } else {
                latestByAuthor[event.author.id] = event
            }
        }

        let agents: [Agent] = tree.members.map { member in
            let journal = history[member.id] ?? ThreadHistory()
            let latest = latestByAuthor[member.id]
            // Last-known messages are useful while the database is busy, but
            // a cached turn must never count as evidence of a running agent.
            let state = historyIsCurrent ? journal.state(at: now, latestPublic: latest?.date) : .unknown
            let isCurrent = latest.map { $0.date >= (journal.turnStart ?? .distantPast) } ?? false
            let lastActive = max(journal.lastActivity ?? member.updated, latest?.date ?? .distantPast)
            let focus: String
            if state == .waiting {
                focus = journal.waitingForAgents ? "Waiting for agents" : "Waiting for input"
            } else if let role = member.role, !["default", "worker", "explorer"].contains(role) {
                focus = role
            } else if state == .active, let work = journal.recentWork {
                focus = work
            } else if isCurrent, let latest {
                focus = latest.summary
            } else if state == .active {
                focus = journal.lastTool ?? "In progress"
            } else {
                focus = state.rawValue
            }
            let summary: String
            if let latest {
                // A previous result isn't evidence for what an agent is doing
                // in a new (possibly encrypted) assignment.
                summary = isCurrent ? latest.summary : "Last public update: \(latest.summary)"
            } else if let earlier = earlierByAuthor[member.id] {
                summary = "Last public update: \(earlier)"
            } else if let lastTool = journal.lastTool {
                summary = "Last recorded activity: \(lastTool.lowercased()). No readable update yet."
            } else {
                summary = "No readable update from this agent yet."
            }
            return Agent(person: member.person, parentID: member.parentID, nickname: member.nickname,
                         state: state, lastActive: lastActive, focus: focus, summary: summary, depth: member.depth)
        }

        let latest = activities.first { !$0.fromEarlierRollout }
        let updated = max(latest?.date ?? .distantPast, agents.map(\.lastActive).max() ?? tree.root.updated)
        let summary = Self.taskSummary(events: activities, agents: agents, leadID: tree.id,
                                       leadStart: history[tree.id]?.turnStart, updated: updated)
        return WorkTask(id: tree.id, titleValue: tree.root.title, updated: updated, agents: agents,
                        activities: activities, summary: summary, windows: windows)
    }

    private static func taskSummary(events: [Activity], agents: [Agent], leadID: String,
                                    leadStart: Date?, updated: Date) -> String {
        let readable = events.filter { $0.text != nil && !$0.fromEarlierRollout }
        guard let latest = readable.first else {
            if let recent = agents.filter({ $0.state == .active }).max(by: { $0.lastActive < $1.lastActive }) {
                return "\(recent.person.name) · \(recent.focus)"
            }
            if let earlier = events.first(where: { $0.fromEarlierRollout && $0.text != nil }) {
                let label = earlier.author.id == leadID ? "" : "\(earlier.author.name): "
                return "Last public update: " + label + earlier.summary
            }
            return "No public updates recorded."
        }
        // The overview has two separate lines: the lead's account of the
        // task, then the latest exchange. Don't reuse an old task's conclusion
        // as a description of a new turn or supersede later lead instructions.
        if let lead = readable.first(where: { $0.author.id == leadID }),
           lead.date >= (leadStart ?? .distantPast),
           updated.timeIntervalSince(lead.date) <= 900,
           lead.kind != .board || lead.id == latest.id {
            return lead.summary
        }
        let label = latest.author.id == leadID ? "" : "\(latest.author.name): "
        let stale = latest.date < (leadStart ?? .distantPast) || updated.timeIntervalSince(latest.date) > 3_600
        return (stale ? "Last public update: " : "") + label + latest.summary
    }
}
