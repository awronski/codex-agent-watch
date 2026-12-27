import Foundation

/// A public, typed projection. No command output, private reasoning, user
/// prompts, files or raw JSONL are loaded into the viewer.
struct HistoryRecord: Sendable {
    struct Recipient: Equatable, Sendable {
        let id: String?
        let path: String?
    }

    let id: String
    let ordinal: Int64
    let fromEarlierRollout: Bool
    let date: Date
    let kind: EventKind
    let recipients: [Recipient]
    let body: String?
    let summary: String
}

struct ThreadHistory: Sendable {
    var turnStatus: String = ""
    var turnStart: Date?
    var turnEnd: Date?
    var lastActivity: Date?
    var lastTool: String?
    var recentWork: String?
    var waitingForAgents: Bool { pendingWaitOrdinal != nil }
    var hasPendingWait = false
    var records: [HistoryRecord] = []
    var hasEarlier = false
    fileprivate var high: Int64 = -1
    fileprivate(set) var low: Int64 = 0
    fileprivate(set) var originalLow: Int64?
    fileprivate var requestedSpan: Int64 = 0
    fileprivate var originalSpan: Int64 = 0
    fileprivate(set) var projectionID: String?
    fileprivate var pendingWaitOrdinal: Int64?

    func state(at now: Date, latestPublic: Date? = nil) -> AgentState {
        switch turnStatus {
        case "completed": return .finished
        case "interrupted", "cancelled", "canceled": return .interrupted
        case "failed", "error": return .failed
        case "waitingOnApproval", "waitingOnUserInput", "waiting": return .waiting
        case "inProgress", "in_progress", "running":
            guard turnEnd == nil, let last = lastActivity ?? turnStart else { return .unknown }
            let age = now.timeIntervalSince(max(last, latestPublic ?? last))
            if age < -60 { return .unknown }
            if age >= 300 { return .quiet }
            return hasPendingWait ? .waiting : .active
        default: return .unknown
        }
    }
}

/// Use the same narrow, indexed ordinal ranges Codex pages by. An exceptionally
/// long session can have hundreds of thousands of items and a multi-GB rollout.
struct HistoryReader {
    private let database: ReadOnlyDatabase
    private let hasCompletion: Bool
    private let hasTurnID: Bool
    static let initialWindow: Int64 = 1_500
    static let windowIncrement: Int64 = 4_500

    /// Keep the first load small. Repeated requests double the additional
    /// range up to 16 increments, rather than rescanning a long task hundreds
    /// of times. A cold read and the equivalent sequence use the same budget.
    private static func earlierSpan(pages: Int) -> Int64 {
        let ramp = min(4, max(0, pages))
        let increment = 1 << ramp
        let units = (increment - 1) + max(0, pages - ramp) * increment
        return Int64(units) * windowIncrement
    }

    init(_ database: ReadOnlyDatabase) throws {
        self.database = database
        try database.requireTable("thread_turns", columns: ["thread_id", "status", "rollout_ordinal", "started_at", "completed_at"])
        let columns = try database.columns("thread_items")
        guard columns.isSuperset(of: ["thread_id", "item_id", "rollout_ordinal", "created_at_ms", "item_type", "item_json"]) else {
            throw ReadFailure.incompatible
        }
        hasCompletion = columns.contains("completed_at_ms")
        hasTurnID = columns.contains("turn_id")
    }

    func read(_ thread: ThreadInfo, cached: ThreadHistory?, pages: Int) throws -> ThreadHistory {
        var id = thread.historyID
        var value = ThreadHistory()
        var startOrdinal: Int64 = 0
        func latestTurn() throws {
            try database.query("""
                SELECT status, started_at, completed_at, rollout_ordinal FROM thread_turns
                WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
                """, [.text(id)]) { row in
                value.turnStatus = row.text(0)
                if row.present(1) { value.turnStart = Date(timeIntervalSince1970: Double(row.number(1))) }
                if row.present(2) { value.turnEnd = Date(timeIntervalSince1970: Double(row.number(2))) }
                startOrdinal = row.number(3)
            }
        }
        try latestTurn()
        if value.turnStatus.isEmpty && id != thread.id {
            id = thread.id
            try latestTurn()
        }
        value.projectionID = id
        let completed = hasCompletion ? "completed_at_ms" : "NULL"
        try database.query("""
            SELECT rollout_ordinal, created_at_ms, \(completed), item_type FROM thread_items
            WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1
            """, [.text(id)]) { row in
            value.high = row.number(0)
            value.lastActivity = Date(milliseconds: max(row.number(1), row.number(2)))
            if value.high >= startOrdinal {
                switch row.text(3) {
                case "commandExecution": value.lastTool = row.present(2) ? "Ran a command" : "Running a command"
                case "fileChange": value.lastTool = row.present(2) ? "File update" : "Editing files"
                case "webSearch": value.lastTool = "Web research"
                case "imageView": value.lastTool = "Reviewing an image"
                case "imageGeneration": value.lastTool = "Image generation"
                case "requestUserInput", "userInputRequest", "approvalRequest":
                    value.hasPendingWait = !row.present(2)
                default: break
                }
            }
        }
        value.lastActivity = [value.lastActivity, value.turnStart, value.turnEnd].compactMap { $0 }.max()
        let previous = cached?.projectionID == id ? cached : nil
        try page(&value, current: id, original: thread.id, previous: previous, pages: pages)
        // A basename, not a diff or a command, gives useful context for agents
        // with no public messages or role. Never cross the latest turn boundary.
        if value.turnEnd == nil, value.high >= startOrdinal {
            value.recentWork = try recentWork(thread: id, since: max(startOrdinal, value.high - 60))
        }
        // An edit, deletion or change of item type can leave both maximum
        // ordinals unchanged. Rebuild membership from the loaded range, reusing
        // only the display text of messages whose contents still match.
        let prior = Dictionary(uniqueKeysWithValues: (previous?.records ?? []).map { ($0.id, $0) })
        var records: [String: HistoryRecord] = [:]
        func consume(_ row: ReadOnlyDatabase.Row, projection: String) {
            let fromEarlierRollout = projection != id
            let itemID = row.text(0)
            let ordinal = row.number(1)
            let date = Date(milliseconds: row.number(2))
            let type = row.text(3)
            // Item IDs can repeat in another turn. Use the projection's
            // (turn, item) key, or its unique ordinal on older schemas.
            let turnKey = row.value(9)?.nonEmpty.flatMap { turn in
                itemID.isEmpty ? nil : "t\(turn.utf8.count):\(turn):\(itemID)"
            }
            let eventID = "\(projection):" + (turnKey ?? "i\(ordinal)")
            var kind: EventKind
            var recipients: [HistoryRecord.Recipient] = []
            var body: String?
            var brief: String?
            switch type {
            case "agentMessage":
                // agentMessage is Codex's user-visible assistant output, not
                // a tool call or an encrypted inter-agent payload.
                guard let raw = row.value(4) else { return }
                if let old = prior[eventID], old.body == raw {
                    body = raw
                    brief = old.summary
                } else {
                    guard let safe = DisplayText.publicBody(raw) else { return }
                    body = safe
                    brief = Summary.brief(safe)
                }
                let phase = row.value(5)
                kind = (phase == "final_answer" || phase == "finalAnswer") ? .result : .progress
            case "subAgentActivity":
                switch row.value(5) {
                case "interacted": kind = .direct
                case "started": kind = .assignment
                default: return // The actual final answer is an agentMessage on the child.
                }
                recipients = [.init(id: row.value(6)?.trimmed.nonEmpty, path: row.value(7)?.trimmed.nonEmpty)]
            case "collabAgentToolCall":
                let tool = row.value(5)
                let status = row.value(8)
                if !fromEarlierRollout && ordinal >= startOrdinal && tool == "wait" && status == "inProgress" {
                    value.pendingWaitOrdinal = ordinal
                }
                guard status == "completed" else { return }
                switch tool {
                case "sendMessage", "followupTask", "sendInput": kind = .direct
                case "spawnAgent": kind = .assignment
                default: return
                }
                // Legacy calls can address multiple agents. Keep each valid
                // recipient, even if another entry is missing or malformed.
                guard let raw = row.value(6),
                      let ids = try? JSONSerialization.jsonObject(with: Data(raw.utf8)) as? [Any] else { return }
                recipients = ids.compactMap { value in
                    guard let peer = (value as? String)?.trimmed.nonEmpty else { return nil }
                    return .init(id: peer, path: nil)
                }
            default: return
            }
            // Rotation can copy an item. A repeated ordinal, key or identical
            // sentence alone isn't enough to collapse two separate messages.
            if fromEarlierRollout, let turnKey, let current = records["\(id):\(turnKey)"],
               current.date == date, current.kind == kind, current.body == body,
               current.recipients == recipients { return }
            let summary = brief ?? (kind == .direct ? "Message text unavailable" : "Assignment text unavailable")
            records[eventID] = HistoryRecord(id: eventID, ordinal: ordinal, fromEarlierRollout: fromEarlierRollout,
                                             date: date, kind: kind, recipients: recipients, body: body, summary: summary)
        }
        let select = """
            SELECT item_id, rollout_ordinal, created_at_ms, item_type,
                CASE WHEN item_type='agentMessage' THEN json_extract(item_json,'$.text') END,
                CASE item_type WHEN 'agentMessage' THEN json_extract(item_json,'$.phase')
                    WHEN 'subAgentActivity' THEN json_extract(item_json,'$.kind')
                    ELSE json_extract(item_json,'$.tool') END,
                CASE WHEN item_type='subAgentActivity' AND json_type(item_json,'$.agentThreadId')='text'
                    THEN json_extract(item_json,'$.agentThreadId')
                    WHEN item_type='collabAgentToolCall' AND json_type(item_json,'$.receiverThreadIds')='array'
                    THEN json_extract(item_json,'$.receiverThreadIds') END,
                CASE WHEN item_type='subAgentActivity' AND json_type(item_json,'$.agentPath')='text'
                    THEN json_extract(item_json,'$.agentPath') END,
                CASE WHEN item_type='collabAgentToolCall' THEN json_extract(item_json,'$.status') END,
                \(hasTurnID ? "turn_id" : "NULL")
            FROM thread_items
            WHERE thread_id=? AND rollout_ordinal>=?
              AND item_type IN ('agentMessage','subAgentActivity','collabAgentToolCall') AND json_valid(item_json)
            """
        if value.high >= 0 {
            try database.query(select, [.text(id), .number(value.low)]) { consume($0, projection: id) }
        }
        if let low = value.originalLow {
            try database.query(select, [.text(thread.id), .number(low)]) { consume($0, projection: thread.id) }
        }
        value.records = records.values.sorted { $0.ordinal > $1.ordinal }
        value.hasPendingWait = value.hasPendingWait || value.pendingWaitOrdinal != nil
        return value
    }

    /// Spend each additional page on the current projection first, then on
    /// the same thread's original history. Their ordinal spaces are separate.
    /// Retain both lower bounds when new messages arrive or the tail shrinks.
    private func page(_ value: inout ThreadHistory, current: String, original: String,
                      previous: ThreadHistory?, pages: Int) throws {
        func firstOrdinal(_ id: String) throws -> Int64 {
            var first: Int64 = 0
            try database.query("SELECT rollout_ordinal FROM thread_items WHERE thread_id=? ORDER BY rollout_ordinal LIMIT 1",
                               [.text(id)]) { first = max(0, $0.number(0)) }
            return first
        }
        let priorSpan = previous?.requestedSpan ?? 0
        let spentOnOriginal = previous?.originalSpan ?? 0
        value.requestedSpan = max(Self.earlierSpan(pages: pages), priorSpan)
        var remaining = value.requestedSpan - priorSpan
        if value.high >= 0 {
            let recent = max(0, value.high - Self.initialWindow - (priorSpan - spentOnOriginal))
            let retained = previous.flatMap { $0.high < 0 ? nil : $0.low }
            let start = min(recent, retained ?? recent)
            value.low = max(0, start - remaining)
            if start > 0 {
                let first = try firstOrdinal(current)
                value.hasEarlier = first < value.low
                remaining = max(0, remaining - max(0, start - first))
            }
        }
        guard current != original, !value.hasEarlier || previous?.originalLow != nil else { return }
        var last: Int64?
        try database.query("SELECT rollout_ordinal FROM thread_items WHERE thread_id=? ORDER BY rollout_ordinal DESC LIMIT 1",
                           [.text(original)]) { last = $0.number(0) }
        guard let last, last >= 0 else { return }
        guard remaining > 0 || previous?.originalLow != nil else {
            value.hasEarlier = true
            return
        }
        let start = min(previous?.originalLow ?? last, last - spentOnOriginal)
        let low = max(0, start - remaining)
        value.originalSpan = spentOnOriginal + remaining
        value.originalLow = low
        if low > 0, try firstOrdinal(original) < low { value.hasEarlier = true }
    }

    private func recentWork(thread id: String, since ordinal: Int64) throws -> String? {
        var result: String?
        let keys: [ReadOnlyDatabase.Parameter] = [.text(id), .number(ordinal)]
        func fileName(_ row: ReadOnlyDatabase.Row) -> String? {
            guard let name = row.value(0)?.split(separator: "/").last, !name.isEmpty else { return nil }
            return DisplayText.safe(Summary.plain(String(name))).clipped(60)
        }
        try database.query("""
            SELECT json_extract(item_json,'$.changes[0].path'), json_extract(item_json,'$.status')
            FROM thread_items WHERE thread_id=? AND item_type='fileChange' AND rollout_ordinal>=?
            AND CASE WHEN json_valid(item_json) THEN json_extract(item_json,'$.status') IN ('completed','inProgress') END
            ORDER BY rollout_ordinal DESC LIMIT 1
            """, keys) { row in
            if let name = fileName(row) { result = (row.text(1) == "completed" ? "Edited " : "Editing ") + name }
        }
        if let result { return result }
        // Only structured read metadata, never commands, arguments, search
        // terms or stdout. Skip large outputs rather than parsing a log.
        try database.query("""
            WITH recent AS (
                SELECT rollout_ordinal,
                       CASE WHEN length(CAST(item_json AS BLOB))<131072 AND json_valid(item_json)
                       THEN CASE WHEN json_type(item_json,'$.commandActions')='array' AND
                              COALESCE(json_extract(item_json,'$.status'),'completed')='completed'
                            THEN json_extract(item_json,'$.commandActions') END END AS actions
                FROM thread_items WHERE thread_id=? AND item_type='commandExecution' AND rollout_ordinal>=?
                ORDER BY rollout_ordinal DESC LIMIT 8
            )
            SELECT json_extract(action.value,'$.path') FROM recent, json_each(recent.actions) AS action
            WHERE CASE WHEN action.type='object' THEN json_extract(action.value,'$.type')='read' END
            ORDER BY rollout_ordinal DESC, action.key DESC LIMIT 1
            """, keys) { row in
            if let name = fileName(row) { result = "Read " + name }
        }
        return result
    }
}
